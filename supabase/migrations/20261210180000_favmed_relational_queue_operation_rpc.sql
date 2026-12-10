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
     where service_day = v_day
     returning version into v_version;
  else
    select coalesce(d.version,0) into v_version
      from app_private.favmed_queue_day_versions d
     where d.service_day = v_day;
    v_version := coalesce(v_version,0);
  end if;

  select
    coalesce(jsonb_agg(s.service_name order by s.service_position),'[]'::jsonb),
    coalesce(jsonb_agg(distinct s.room_name) filter (where s.room_name is not null),'[]'::jsonb),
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

  select coalesce(v_entry.original_payload,'{}'::jsonb) || jsonb_build_object(
    'id',v_entry.source_patient_id,
    'day',v_entry.service_day::text,
    'name',coalesce(v_entry.patient_name,'Paciente'),
    'cpf',v_entry.cpf,
    'birthDate',v_entry.birth_date,
    'company',v_entry.company,
    'insurance',v_entry.insurance,
    'insuranceId',v_entry.insurance_id,
    'job',v_entry.job,
    'status',v_entry.status,
    'services',v_services,
    'rooms',v_rooms,
    'examTypes',v_types,
    'examsByRoom',coalesce(v_exams_by_room,'{}'::jsonb),
    'serviceStates',v_states,
    'activeService',v_entry.active_service,
    'calledService',v_entry.called_service,
    'calledLabel',v_entry.called_label,
    'callDisplayMode',v_entry.call_display_mode,
    'calledAt',v_entry.called_at_epoch_ms,
    'attendingAt',v_entry.attending_at_epoch_ms,
    'attendedAt',v_entry.attended_at_epoch_ms,
    'releasedAt',v_entry.released_at_epoch_ms,
    'exitTime',v_entry.exit_time
  ) into v_result_patient
  from app_private.favmed_queue_entries e
  where e.id = v_entry.id;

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


revoke all on function app_private.favmed_apply_relational_queue_operation(uuid,text,text,text,text) from public, anon;
grant execute on function app_private.favmed_apply_relational_queue_operation(uuid,text,text,text,text) to authenticated;

create or replace function public.favmed_apply_relational_queue_operation(
  p_operation_id uuid,
  p_patient_id text,
  p_service text,
  p_action text,
  p_call_label text default null
) returns jsonb
language sql
security invoker
set search_path = ''
as $function$
  select app_private.favmed_apply_relational_queue_operation(
    p_operation_id,p_patient_id,p_service,p_action,p_call_label
  );
$function$;

revoke all on function public.favmed_apply_relational_queue_operation(uuid,text,text,text,text) from public, anon;
grant execute on function public.favmed_apply_relational_queue_operation(uuid,text,text,text,text) to authenticated;
