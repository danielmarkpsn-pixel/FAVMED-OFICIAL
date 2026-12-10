-- Keep relational read/write versions aligned with the existing Realtime broadcast channel.
-- The legacy trigger broadcasts queue_changed whenever favmed_queue_state.version changes.
CREATE OR REPLACE FUNCTION app_private.favmed_get_relational_queue(p_public boolean DEFAULT false, p_day text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare
  v_role text;
  v_today date := app_private.favmed_local_day();
  v_requested_day date;
  v_version bigint := 0;
  v_queue jsonb;
begin
  if p_public then
    if auth.uid() is not null then
      select p.role into v_role from public.profiles p
       where p.id=auth.uid() and p.active=true;
      if v_role is null then
        raise exception 'Perfil inativo ou não autorizado' using errcode='42501';
      end if;
    end if;
    if p_day is null or p_day !~ '^\d{4}-\d{2}-\d{2}$' or p_day <> v_today::text then
      raise exception 'A tela de chamadas só pode consultar o dia atual' using errcode='22023';
    end if;
    v_requested_day := v_today;
  else
    select p.role into v_role from public.profiles p
     where p.id=auth.uid() and p.active=true;
    if coalesce(v_role,'') not in ('master','administrador','recepcao','profissional') then
      raise exception 'Perfil sem acesso à fila administrativa' using errcode='42501';
    end if;
    if p_day is not null then
      if p_day !~ '^\d{4}-\d{2}-\d{2}$' then
        raise exception 'Data da fila inválida' using errcode='22023';
      end if;
      v_requested_day := p_day::date;
    else
      v_requested_day := v_today;
    end if;
  end if;

  select coalesce(s.version,0) into v_version
    from app_private.favmed_queue_state s
   where s.singleton=true;

  select coalesce(jsonb_agg(
    case when p_public then
      jsonb_build_object(
        'id',e.source_patient_id,
        'name',coalesce(nullif(btrim(e.patient_name),''),'Paciente'),
        'room',coalesce((select s.room_name from app_private.favmed_queue_entry_services s
                          where s.queue_entry_id=e.id order by s.service_position limit 1),''),
        'rooms',coalesce(sv.rooms,'[]'::jsonb),
        'services',coalesce(sv.services,'[]'::jsonb),
        'service',coalesce(sv.service_text,''),
        'serviceStates',coalesce(sv.service_states_public,'{}'::jsonb),
        'status',e.status,
        'priority',case when e.priority then true else null end,
        'created',e.created_epoch_ms,
        'time',to_char(to_timestamp(e.created_epoch_ms/1000.0) at time zone 'America/Manaus','HH24:MI'),
        'day',e.service_day::text
      ) || jsonb_build_object('receptionCall',case
          when jsonb_typeof(e.reception_call)='object' then jsonb_build_object(
            'status',e.reception_call->'status',
            'service',e.reception_call->'service',
            'callLabel',e.reception_call->'callLabel',
            'updatedAt',e.reception_call->'updatedAt'
          ) else null end)
    else
      jsonb_strip_nulls(jsonb_build_object(
        'id',e.source_patient_id,
        'name',coalesce(nullif(btrim(e.patient_name),''),'Paciente'),
        'cpf',e.cpf,
        'birthDate',e.birth_date,
        'company',e.company,
        'insurance',e.insurance,
        'insuranceId',e.insurance_id,
        'job',e.job,
        'document',e.document,
        'status',e.status,
        'priority',case when e.priority_present then e.priority else null end,
        'created',e.created_epoch_ms,
        'time',to_char(to_timestamp(e.created_epoch_ms/1000.0) at time zone 'America/Manaus','HH24:MI'),
        'day',e.service_day::text,
        'room',coalesce((select s.room_name from app_private.favmed_queue_entry_services s
                          where s.queue_entry_id=e.id order by s.service_position limit 1),''),
        'rooms',coalesce(sv.rooms,'[]'::jsonb),
        'service',coalesce(sv.service_text,''),
        'services',coalesce(sv.services,'[]'::jsonb),
        'examTypes',coalesce(tp.exam_types,'[]'::jsonb),
        'examsByRoom',coalesce(ex.exams_by_room,'{}'::jsonb),
        'serviceStates',coalesce(sv.service_states,'{}'::jsonb),
        'activeService',e.active_service,
        'calledService',e.called_service,
        'calledLabel',e.called_label,
        'callDisplayMode',e.call_display_mode,
        'calledAt',e.called_at_epoch_ms,
        'attendingAt',e.attending_at_epoch_ms,
        'attendedAt',e.attended_at_epoch_ms,
        'releasedAt',e.released_at_epoch_ms,
        'exitTime',e.exit_time,
        'asoPending',e.aso_pending,
        'asoCompleted',e.aso_completed,
        'asoCompletedAt',e.aso_completed_at_epoch_ms
      )) || jsonb_build_object('document',e.document) || case when e.reception_call_present
        then jsonb_build_object('receptionCall',e.reception_call) else '{}'::jsonb end
    end
    order by e.queue_position,e.created_at
  ),'[]'::jsonb)
  into v_queue
  from app_private.favmed_queue_entries e
  left join lateral (
    select
      coalesce(jsonb_agg(s.service_name order by s.service_position),'[]'::jsonb) services,
      coalesce(jsonb_agg(s.room_name order by s.service_position) filter(where s.room_name is not null),'[]'::jsonb) rooms,
      coalesce(string_agg(s.service_name,', ' order by s.service_position),'') service_text,
      coalesce((
        select jsonb_object_agg(st.service_name,jsonb_strip_nulls(jsonb_build_object(
          'status',coalesce(st.status,'Aguardando'),
          'updatedAt',st.updated_epoch_ms,
          'callLabel',st.call_label
        )) order by st.service_position)
        from app_private.favmed_queue_entry_services st
        where st.queue_entry_id=e.id and st.state_present
      ),'{}'::jsonb) service_states,
      coalesce((
        select jsonb_object_agg(st.service_name,jsonb_build_object(
          'status',coalesce(st.status,'Aguardando'),
          'updatedAt',st.updated_epoch_ms,
          'callLabel',st.call_label
        ) order by st.service_position)
        from app_private.favmed_queue_entry_services st
        where st.queue_entry_id=e.id and st.state_present
      ),'{}'::jsonb) service_states_public
    from app_private.favmed_queue_entry_services s
    where s.queue_entry_id=e.id
  ) sv on true
  left join lateral (
    select coalesce(jsonb_agg(t.exam_type order by t.type_position),'[]'::jsonb) exam_types
      from app_private.favmed_queue_entry_types t where t.queue_entry_id=e.id
  ) tp on true
  left join lateral (
    select coalesce(jsonb_object_agg(r.room_name,coalesce(x.exam_names,'[]'::jsonb)),'{}'::jsonb) exams_by_room
    from app_private.favmed_queue_entry_exam_rooms r
    left join lateral (
      select jsonb_agg(ex.exam_name order by ex.exam_position) exam_names
        from app_private.favmed_queue_entry_exams ex
       where ex.queue_entry_id=e.id and ex.room_name=r.room_name
    ) x on true
    where r.queue_entry_id=e.id
  ) ex on true
  where e.service_day=v_requested_day;

  return jsonb_build_object('queue',coalesce(v_queue,'[]'::jsonb),'version',coalesce(v_version,0));
end;
$function$
;

revoke all on function app_private.favmed_get_relational_queue(boolean,text) from public,anon,authenticated;
grant execute on function app_private.favmed_get_relational_queue(boolean,text) to authenticated;

CREATE OR REPLACE FUNCTION app_private.favmed_get_relational_queue_version()
 RETURNS bigint
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare
  v_role text;
  v_version bigint;
begin
  select p.role into v_role from public.profiles p
   where p.id=auth.uid() and p.active=true;
  if coalesce(v_role,'') not in ('master','administrador','recepcao','profissional') then
    raise exception 'Perfil sem acesso à fila administrativa' using errcode='42501';
  end if;
  select coalesce(s.version,0) into v_version
    from app_private.favmed_queue_state s
   where s.singleton=true;
  return coalesce(v_version,0);
end;
$function$
;

revoke all on function app_private.favmed_get_relational_queue_version() from public,anon,authenticated;
grant execute on function app_private.favmed_get_relational_queue_version() to authenticated;

CREATE OR REPLACE FUNCTION app_private.favmed_apply_relational_queue_operation(p_operation_id uuid, p_patient_id text, p_service text, p_action text, p_call_label text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare
  v_role text;
  v_day date := app_private.favmed_local_day();
  v_entry app_private.favmed_queue_entries%rowtype;
  v_service app_private.favmed_queue_entry_services%rowtype;
  v_request jsonb;
  v_saved_request jsonb;
  v_saved_actor uuid;
  v_saved_result jsonb;
  v_inserted uuid;
  v_now bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_status text;
  v_label text;
  v_changed boolean := false;
  v_total integer := 0;
  v_released integer := 0;
  v_has_active boolean := false;
  v_version bigint := 0;
  v_result_patient jsonb;
  v_services jsonb;
  v_rooms jsonb;
  v_types jsonb;
  v_states jsonb;
  v_exams_by_room jsonb;
begin
  if p_operation_id is null
     or nullif(btrim(p_patient_id), '') is null
     or nullif(btrim(p_service), '') is null
     or p_action not in ('call','repeat','attend','cancel','release') then
    raise exception 'Comando de atendimento inválido' using errcode = '22023';
  end if;

  select p.role into v_role
    from public.profiles p
   where p.id = auth.uid() and p.active = true;
  if coalesce(v_role, '') not in ('master','administrador','profissional') then
    raise exception 'Perfil sem permissão para executar comandos profissionais' using errcode = '42501';
  end if;

  v_request := jsonb_build_object(
    'patient_id', p_patient_id,
    'service', p_service,
    'action', p_action,
    'call_label', coalesce(p_call_label, '')
  );

  insert into app_private.favmed_queue_relational_operations(operation_id, actor_id, request)
  values (p_operation_id, auth.uid(), v_request)
  on conflict (operation_id) do nothing
  returning operation_id into v_inserted;

  if v_inserted is null then
    select o.actor_id, o.request, o.result
      into v_saved_actor, v_saved_request, v_saved_result
      from app_private.favmed_queue_relational_operations o
     where o.operation_id = p_operation_id;
    if v_saved_actor is distinct from auth.uid() or v_saved_request is distinct from v_request then
      raise exception 'Chave de idempotência reutilizada com outro comando' using errcode = '22023';
    end if;
    if v_saved_result is null then
      raise exception 'Comando ainda não confirmado; atualize a fila antes de tentar novamente' using errcode = '55000';
    end if;
    return v_saved_result;
  end if;

  perform pg_advisory_xact_lock(
    hashtext('favmed_relational_queue_patient'),
    hashtext(v_day::text || ':' || p_patient_id)
  );

  select e.* into v_entry
    from app_private.favmed_queue_entries e
   where e.service_day = v_day
     and e.source_patient_id = p_patient_id
   for update;

  if not found then
    raise exception 'Paciente não encontrado na fila do dia atual. Atualize o painel.' using errcode = 'P0002';
  end if;

  select s.* into v_service
    from app_private.favmed_queue_entry_services s
   where s.queue_entry_id = v_entry.id
     and s.service_name = p_service
   for update;

  if not found then
    raise exception 'Este paciente não possui o serviço informado' using errcode = '42501';
  end if;

  v_status := coalesce(v_service.status, 'Aguardando');
  v_label := coalesce(nullif(btrim(p_call_label), ''), p_service);

  if (p_action = 'call' and v_status = 'Chamado')
     or (p_action = 'attend' and v_status = 'Atendendo')
     or (p_action = 'cancel' and v_status = 'Aguardando')
     or (p_action = 'release' and v_status = 'Liberado') then
    v_changed := false;
  else
    if (p_action = 'call' and v_status <> 'Aguardando')
       or (p_action = 'repeat' and v_status <> 'Chamado')
       or (p_action = 'attend' and v_status <> 'Chamado')
       or (p_action = 'cancel' and v_status <> 'Chamado')
       or (p_action = 'release' and v_status <> 'Atendendo') then
      raise exception 'O atendimento já mudou de estado. Atualize o painel para continuar.' using errcode = 'P0001';
    end if;

    if p_action in ('call','repeat') then
      update app_private.favmed_queue_entry_services
         set status = 'Chamado',
             state_present = true,
             call_label = v_label,
             updated_epoch_ms = v_now,
             updated_at = clock_timestamp()
       where id = v_service.id;

      update app_private.favmed_queue_entries
         set active_service = p_service,
             called_service = p_service,
             called_label = v_label,
             call_display_mode = 'room',
             called_at_epoch_ms = v_now,
             status = 'Chamado',
             updated_at = clock_timestamp()
       where id = v_entry.id;
      v_changed := true;

    elsif p_action = 'attend' then
      update app_private.favmed_queue_entry_services
         set status = 'Atendendo',
             state_present = true,
             updated_epoch_ms = v_now,
             updated_at = clock_timestamp()
       where id = v_service.id;

      update app_private.favmed_queue_entries
         set active_service = p_service,
             called_service = p_service,
             attending_at_epoch_ms = v_now,
             status = 'Chamado',
             updated_at = clock_timestamp()
       where id = v_entry.id;
      v_changed := true;

    elsif p_action = 'cancel' then
      update app_private.favmed_queue_entry_services
         set status = 'Aguardando',
             state_present = true,
             updated_epoch_ms = v_now,
             updated_at = clock_timestamp()
       where id = v_service.id;

      update app_private.favmed_queue_entries
         set called_service = case when called_service = p_service then null else called_service end,
             called_label = case when called_service = p_service then null else called_label end,
             called_at_epoch_ms = case when called_service = p_service then null else called_at_epoch_ms end,
             active_service = case when active_service = p_service then null else active_service end,
             updated_at = clock_timestamp()
       where id = v_entry.id;

      select coalesce(bool_or(lower(coalesce(s.status,'')) in ('chamado','atendendo')),false)
        into v_has_active
        from app_private.favmed_queue_entry_services s
       where s.queue_entry_id = v_entry.id;
      update app_private.favmed_queue_entries
         set status = case when v_has_active then 'Chamado' else 'Aguardando' end
       where id = v_entry.id;
      v_changed := true;

    elsif p_action = 'release' then
      update app_private.favmed_queue_entry_services
         set status = 'Liberado',
             state_present = true,
             updated_epoch_ms = v_now,
             updated_at = clock_timestamp()
       where id = v_service.id;

      select count(*),
             count(*) filter (where lower(coalesce(s.status,'')) = 'liberado'),
             coalesce(bool_or(lower(coalesce(s.status,'')) in ('chamado','atendendo')),false)
        into v_total, v_released, v_has_active
        from app_private.favmed_queue_entry_services s
       where s.queue_entry_id = v_entry.id
         and upper(btrim(s.service_name)) <> 'ATENDIMENTO MÉDICO'
         and coalesce(s.room_name,'') !~* '^Sala[[:space:]]*5([[:space:]]|$)';

      update app_private.favmed_queue_entries
         set active_service = p_service,
             released_at_epoch_ms = v_now,
             status = case
               when v_total > 0 and v_released = v_total then 'Atendido'
               when v_has_active then 'Chamado'
               else 'Aguardando'
             end,
             attended_at_epoch_ms = case when v_total > 0 and v_released = v_total then v_now else attended_at_epoch_ms end,
             exit_time = case when v_total > 0 and v_released = v_total
               then to_char(clock_timestamp() at time zone 'America/Manaus','HH24:MI')
               else exit_time end,
             updated_at = clock_timestamp()
       where id = v_entry.id;
      v_changed := true;
    end if;
  end if;

  select e.* into v_entry from app_private.favmed_queue_entries e where e.id = v_entry.id;

  if v_changed then
    insert into app_private.favmed_queue_day_versions(service_day, version, updated_at, updated_by)
    values (v_day, 0, now(), auth.uid())
    on conflict (service_day) do nothing;

    update app_private.favmed_queue_day_versions
       set version = version + 1,
           updated_at = now(),
           updated_by = auth.uid()
     where service_day = v_day;

    insert into app_private.favmed_queue_state(singleton,queue,version)
    values(true,'[]'::jsonb,0)
    on conflict(singleton) do nothing;
    update app_private.favmed_queue_state
       set version=version+1,updated_at=now(),updated_by=auth.uid()
     where singleton=true
     returning version into v_version;
  else
    select coalesce(s.version,0) into v_version
      from app_private.favmed_queue_state s
     where s.singleton=true;
    v_version := coalesce(v_version,0);
  end if;

  select
    coalesce(jsonb_agg(s.service_name order by s.service_position),'[]'::jsonb),
    coalesce(jsonb_agg(s.room_name order by s.service_position),'[]'::jsonb),
    coalesce((select jsonb_agg(t.exam_type order by t.type_position)
                from app_private.favmed_queue_entry_types t where t.queue_entry_id = v_entry.id),'[]'::jsonb),
    coalesce(jsonb_object_agg(s.service_name,jsonb_build_object(
      'status',coalesce(s.status,'Aguardando'),
      'updatedAt',s.updated_epoch_ms,
      'callLabel',s.call_label
    ) order by s.service_position),'{}'::jsonb)
  into v_services,v_rooms,v_types,v_states
  from app_private.favmed_queue_entry_services s
  where s.queue_entry_id = v_entry.id;

  select coalesce(jsonb_object_agg(x.room_name,x.exam_names),'{}'::jsonb)
    into v_exams_by_room
    from (
      select ex.room_name,jsonb_agg(ex.exam_name order by ex.exam_position) exam_names
        from app_private.favmed_queue_entry_exams ex
       where ex.queue_entry_id = v_entry.id
       group by ex.room_name
    ) x;

  select patient_row
    into v_result_patient
    from jsonb_array_elements(
      app_private.favmed_get_relational_queue(false,v_day::text)->'queue'
    ) patient_row
   where patient_row->>'id'=p_patient_id;

  v_saved_result := jsonb_build_object(
    'changed',v_changed,
    'patient',v_result_patient,
    'version',coalesce(v_version,0),
    'operation_id',p_operation_id
  );

  update app_private.favmed_queue_relational_operations
     set result = v_saved_result
   where operation_id = p_operation_id;

  return v_saved_result;
end;
$function$
;

revoke all on function app_private.favmed_apply_relational_queue_operation(uuid,text,text,text,text) from public,anon;
grant execute on function app_private.favmed_apply_relational_queue_operation(uuid,text,text,text,text) to authenticated;

CREATE OR REPLACE FUNCTION app_private.favmed_update_relational_queue_patients(p_changes jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare
  v_role text;
  v_today date:=app_private.favmed_local_day();
  v_current_queue jsonb;
  v_change jsonb;
  v_id text;
  v_expected jsonb;
  v_patient jsonb;
  v_current jsonb;
  v_merged jsonb;
  v_entry_id uuid;
  v_position bigint;
  v_old_aso_completed boolean;
  v_new_aso_completed boolean;
  v_changed boolean:=false;
  v_version bigint;
  v_change_count integer;
begin
  select p.role into v_role from public.profiles p
   where p.id=auth.uid() and p.active=true;
  if coalesce(v_role,'') not in ('master','administrador','recepcao','profissional') then
    raise exception 'Perfil sem permissão para alterar a fila' using errcode='42501';
  end if;

  if p_changes is null or jsonb_typeof(p_changes)<>'array' then
    raise exception 'As alterações da fila devem ser enviadas como uma lista JSON' using errcode='22023';
  end if;
  v_change_count:=jsonb_array_length(p_changes);
  if v_change_count<1 or v_change_count>200 then
    raise exception 'A operação deve conter entre 1 e 200 alterações' using errcode='22023';
  end if;
  if pg_column_size(p_changes)>8388608 then
    raise exception 'O lote de alterações excede o limite de 8 MB' using errcode='22023';
  end if;

  if exists(
    select 1 from jsonb_array_elements(p_changes) c(value)
     where jsonb_typeof(c.value)<>'object'
        or not(c.value?'id') or not(c.value?'expected') or not(c.value?'patient')
        or nullif(btrim(c.value->>'id'),'') is null
        or (jsonb_typeof(c.value->'expected')<>'null' and (
          jsonb_typeof(c.value->'expected')<>'object'
          or c.value->'expected'->>'id' is distinct from c.value->>'id'
          or c.value->'expected'->>'day' is distinct from v_today::text))
        or (jsonb_typeof(c.value->'patient')<>'null' and (
          jsonb_typeof(c.value->'patient')<>'object'
          or c.value->'patient'->>'id' is distinct from c.value->>'id'
          or c.value->'patient'->>'day' is distinct from v_today::text))
  ) then
    raise exception 'Uma ou mais alterações possuem identificador, paciente ou data inválidos' using errcode='22023';
  end if;
  if exists(select 1 from jsonb_array_elements(p_changes) c(value) group by c.value->>'id' having count(*)>1) then
    raise exception 'O lote contém alterações duplicadas para o mesmo paciente' using errcode='22023';
  end if;
  if exists(select 1 from jsonb_array_elements(p_changes) c(value)
     where jsonb_typeof(c.value->'patient')='object' and pg_column_size(c.value->'patient')>33554432) then
    raise exception 'Um registro de paciente excede o limite permitido' using errcode='22023';
  end if;

  -- Lock changed patients in a deterministic order; this shares the same lock namespace
  -- as the dedicated professional call/attend/release RPC.
  for v_id in select c.value->>'id' from jsonb_array_elements(p_changes) c(value) order by c.value->>'id'
  loop
    perform pg_advisory_xact_lock(hashtext('favmed_relational_queue_patient'),hashtext(v_today::text||':'||v_id));
  end loop;

  v_current_queue:=app_private.favmed_get_relational_queue(false,v_today::text)->'queue';

  for v_change in select c.value from jsonb_array_elements(p_changes) c(value) order by c.value->>'id'
  loop
    v_id:=v_change->>'id';
    v_expected:=case when jsonb_typeof(v_change->'expected')='null' then null else v_change->'expected' end;
    v_patient:=case when jsonb_typeof(v_change->'patient')='null' then null else v_change->'patient' end;

    select x into v_current from jsonb_array_elements(v_current_queue) x where x->>'id'=v_id limit 1;
    v_merged:=app_private.favmed_merge_queue_patient_patch(v_expected,v_current,v_patient,v_id);

    if v_role='profissional' then
      if v_expected is null or v_merged is null then
        raise exception 'O profissional só pode atualizar o andamento dos atendimentos existentes' using errcode='42501';
      end if;
      if (v_expected-array[
        'status','serviceStates','activeService','calledAt','calledService','calledLabel',
        'callDisplayMode','attendingAt','attendedAt','exitTime','releasedAt'
      ]::text[]) is distinct from
      (v_merged-array[
        'status','serviceStates','activeService','calledAt','calledService','calledLabel',
        'callDisplayMode','attendingAt','attendedAt','exitTime','releasedAt'
      ]::text[]) then
        raise exception 'O profissional só pode alterar o status dos atendimentos' using errcode='42501';
      end if;
    end if;

    if v_merged is not distinct from v_current then
      continue;
    end if;

    if v_merged is null then
      delete from app_private.favmed_queue_entries
       where service_day=v_today and source_patient_id=v_id;
      v_changed:=true;
      continue;
    end if;

    select id,queue_position,aso_completed into v_entry_id,v_position,v_old_aso_completed
      from app_private.favmed_queue_entries
     where service_day=v_today and source_patient_id=v_id
     for update;

    if v_entry_id is null then
      select coalesce(max(queue_position),0)+1 into v_position
        from app_private.favmed_queue_entries where service_day=v_today;
      v_old_aso_completed:=null;
    end if;

    v_new_aso_completed:=case when jsonb_typeof(v_merged->'asoCompleted')='boolean'
      then (v_merged->>'asoCompleted')::boolean else null end;

    perform set_config('app.favmed_sync_from_json','on',true);
    v_entry_id:=app_private.upsert_relational_queue_patient(v_today,v_position,v_merged);
    perform set_config('app.favmed_sync_from_json','off',true);

    perform app_private.capture_finance_events_from_relational_entry(v_entry_id);

    if v_old_aso_completed is true and v_new_aso_completed is false then
      delete from public.favmed_finance_exam_events f
       where f.service_day=v_today and f.patient_key=v_id
         and f.room_name ~* '^Sala[[:space:]]*5([[:space:]]|$)';
    end if;

    v_changed:=true;
  end loop;

  if not v_changed then
    select coalesce(s.version,0) into v_version from app_private.favmed_queue_state s where s.singleton=true;
    return jsonb_build_object('version',coalesce(v_version,0),'updated_at',now(),'changed',false);
  end if;

  insert into app_private.favmed_queue_day_versions(service_day,version,updated_at,updated_by)
  values(v_today,0,now(),auth.uid()) on conflict(service_day) do nothing;
  update app_private.favmed_queue_day_versions
     set version=version+1,updated_at=now(),updated_by=auth.uid()
   where service_day=v_today;

  insert into app_private.favmed_queue_state(singleton,queue,version)
  values(true,'[]'::jsonb,0)
  on conflict(singleton) do nothing;
  update app_private.favmed_queue_state
     set version=version+1,updated_at=now(),updated_by=auth.uid()
   where singleton=true returning version into v_version;

  return jsonb_build_object('version',coalesce(v_version,0),'updated_at',now(),'changed',true);
end;
$function$
;

revoke all on function app_private.favmed_update_relational_queue_patients(jsonb) from public,anon,authenticated;
