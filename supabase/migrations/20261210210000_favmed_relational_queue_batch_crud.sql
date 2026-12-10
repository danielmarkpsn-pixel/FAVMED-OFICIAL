-- Relational-native patient create/update/delete batch RPC.
-- The payload is an API command; normalized tables remain the operational source.
CREATE OR REPLACE FUNCTION app_private.upsert_relational_queue_patient(p_day date, p_position bigint, p_patient jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare
  v_patient_id text;
  v_entry_id uuid;
  v_services jsonb;
  v_rooms jsonb;
  v_exams_by_room jsonb;
  v_exam_types jsonb;
begin
  if p_day is null or jsonb_typeof(p_patient)<>'object'
     or nullif(btrim(p_patient->>'id'),'') is null
     or p_patient->>'day' is distinct from p_day::text then
    raise exception 'Paciente relacional inválido' using errcode='22023';
  end if;

  v_patient_id:=p_patient->>'id';
  v_services:=case
    when jsonb_typeof(p_patient->'services')='array' then p_patient->'services'
    when nullif(p_patient->>'service','') is not null then jsonb_build_array(p_patient->>'service')
    else '[]'::jsonb end;
  v_rooms:=case when jsonb_typeof(p_patient->'rooms')='array' then p_patient->'rooms' else '[]'::jsonb end;
  v_exams_by_room:=case when jsonb_typeof(p_patient->'examsByRoom')='object' then p_patient->'examsByRoom' else '{}'::jsonb end;
  v_exam_types:=case when jsonb_typeof(p_patient->'examTypes')='array' then p_patient->'examTypes' else '[]'::jsonb end;

  insert into app_private.favmed_queue_entries(
    service_day,source_patient_id,queue_position,patient_name,cpf,birth_date,company,
    insurance,insurance_id,job,document,status,priority,priority_present,created_epoch_ms,
    called_at_epoch_ms,attending_at_epoch_ms,attended_at_epoch_ms,released_at_epoch_ms,
    exit_time,aso_pending,aso_completed,aso_completed_at_epoch_ms,reception_call,
    reception_call_present,original_payload,source_updated_at,updated_at,
    active_service,called_service,called_label,call_display_mode
  ) values (
    p_day,v_patient_id,p_position,p_patient->>'name',p_patient->>'cpf',p_patient->>'birthDate',
    p_patient->>'company',p_patient->>'insurance',p_patient->>'insuranceId',p_patient->>'job',
    p_patient->'document',coalesce(p_patient->>'status','Aguardando'),
    coalesce((p_patient->>'priority')::boolean,false),p_patient ? 'priority',
    case when (p_patient->>'created') ~ '^[0-9]+$' then (p_patient->>'created')::bigint end,
    case when (p_patient->>'calledAt') ~ '^[0-9]+$' then (p_patient->>'calledAt')::bigint end,
    case when (p_patient->>'attendingAt') ~ '^[0-9]+$' then (p_patient->>'attendingAt')::bigint end,
    case when (p_patient->>'attendedAt') ~ '^[0-9]+$' then (p_patient->>'attendedAt')::bigint end,
    case when (p_patient->>'releasedAt') ~ '^[0-9]+$' then (p_patient->>'releasedAt')::bigint end,
    p_patient->>'exitTime',
    case when jsonb_typeof(p_patient->'asoPending')='boolean' then (p_patient->>'asoPending')::boolean end,
    case when jsonb_typeof(p_patient->'asoCompleted')='boolean' then (p_patient->>'asoCompleted')::boolean end,
    case when (p_patient->>'asoCompletedAt') ~ '^[0-9]+$' then (p_patient->>'asoCompletedAt')::bigint end,
    p_patient->'receptionCall',p_patient ? 'receptionCall',p_patient,now(),now(),
    nullif(p_patient->>'activeService',''),nullif(p_patient->>'calledService',''),
    nullif(p_patient->>'calledLabel',''),nullif(p_patient->>'callDisplayMode','')
  )
  on conflict(service_day,source_patient_id) do update set
    queue_position=excluded.queue_position,patient_name=excluded.patient_name,cpf=excluded.cpf,
    birth_date=excluded.birth_date,company=excluded.company,insurance=excluded.insurance,
    insurance_id=excluded.insurance_id,job=excluded.job,document=excluded.document,
    status=excluded.status,priority=excluded.priority,priority_present=excluded.priority_present,
    created_epoch_ms=excluded.created_epoch_ms,called_at_epoch_ms=excluded.called_at_epoch_ms,
    attending_at_epoch_ms=excluded.attending_at_epoch_ms,attended_at_epoch_ms=excluded.attended_at_epoch_ms,
    released_at_epoch_ms=excluded.released_at_epoch_ms,exit_time=excluded.exit_time,
    aso_pending=excluded.aso_pending,aso_completed=excluded.aso_completed,
    aso_completed_at_epoch_ms=excluded.aso_completed_at_epoch_ms,reception_call=excluded.reception_call,
    reception_call_present=excluded.reception_call_present,original_payload=excluded.original_payload,
    source_updated_at=now(),updated_at=now(),active_service=excluded.active_service,
    called_service=excluded.called_service,called_label=excluded.called_label,
    call_display_mode=excluded.call_display_mode
  returning id into v_entry_id;

  insert into app_private.favmed_queue_entry_services(
    queue_entry_id,service_name,room_name,service_position,status,state_present,status_source,
    call_label,updated_epoch_ms,original_state,updated_at
  )
  select v_entry_id,s.value,
    coalesce(v_rooms->>((s.ordinality-1)::integer),p_patient->>'room'),
    s.ordinality::integer,
    coalesce(nullif(p_patient->'serviceStates'->s.value->>'status',''),'Aguardando'),
    coalesce(jsonb_typeof(p_patient->'serviceStates')='object' and (p_patient->'serviceStates') ? s.value,false),
    case when coalesce(jsonb_typeof(p_patient->'serviceStates')='object' and (p_patient->'serviceStates') ? s.value,false)
      then 'source' else 'source_missing_default_awaiting' end,
    p_patient->'serviceStates'->s.value->>'callLabel',
    case when (p_patient->'serviceStates'->s.value->>'updatedAt') ~ '^[0-9]+$'
      then (p_patient->'serviceStates'->s.value->>'updatedAt')::bigint end,
    p_patient->'serviceStates'->s.value,now()
  from jsonb_array_elements_text(v_services) with ordinality s(value,ordinality)
  on conflict(queue_entry_id,service_position) do update set
    service_name=excluded.service_name,room_name=excluded.room_name,
    status=case when excluded.state_present then excluded.status else app_private.favmed_queue_entry_services.status end,
    state_present=excluded.state_present,
    status_source=case when excluded.state_present then excluded.status_source else app_private.favmed_queue_entry_services.status_source end,
    call_label=case when excluded.state_present then excluded.call_label else app_private.favmed_queue_entry_services.call_label end,
    updated_epoch_ms=case when excluded.state_present then excluded.updated_epoch_ms else app_private.favmed_queue_entry_services.updated_epoch_ms end,
    original_state=case when excluded.state_present then excluded.original_state else app_private.favmed_queue_entry_services.original_state end,
    updated_at=now();

  delete from app_private.favmed_queue_entry_services s
   where s.queue_entry_id=v_entry_id
     and not exists(select 1 from jsonb_array_elements_text(v_services) with ordinality x(value,ordinality)
                     where x.ordinality=s.service_position);

  delete from app_private.favmed_queue_entry_exam_rooms where queue_entry_id=v_entry_id;
  insert into app_private.favmed_queue_entry_exam_rooms(queue_entry_id,room_name,room_position)
  select v_entry_id,r.key,r.ordinality::integer
    from jsonb_each(v_exams_by_room) with ordinality r(key,value,ordinality);

  insert into app_private.favmed_queue_entry_exams(queue_entry_id,room_name,exam_name,exam_position)
  select v_entry_id,r.key,x.value,x.ordinality::integer
    from jsonb_each(v_exams_by_room) r
    cross join lateral jsonb_array_elements_text(
      case when jsonb_typeof(r.value)='array' then r.value else '[]'::jsonb end
    ) with ordinality x(value,ordinality)
  on conflict(queue_entry_id,room_name,exam_position) do update set exam_name=excluded.exam_name;

  delete from app_private.favmed_queue_entry_exams ex
   where ex.queue_entry_id=v_entry_id
     and not exists(
       select 1 from jsonb_each(v_exams_by_room) r
       cross join lateral jsonb_array_elements_text(
         case when jsonb_typeof(r.value)='array' then r.value else '[]'::jsonb end
       ) with ordinality x(value,ordinality)
       where r.key=ex.room_name and x.ordinality=ex.exam_position
     );

  insert into app_private.favmed_queue_entry_types(queue_entry_id,exam_type,type_position)
  select v_entry_id,t.value,t.ordinality::integer
    from jsonb_array_elements_text(v_exam_types) with ordinality t(value,ordinality)
  on conflict(queue_entry_id,type_position) do update set exam_type=excluded.exam_type;

  delete from app_private.favmed_queue_entry_types t
   where t.queue_entry_id=v_entry_id
     and not exists(select 1 from jsonb_array_elements_text(v_exam_types) with ordinality x(value,ordinality)
                     where x.ordinality=t.type_position);

  return v_entry_id;
end;
$function$
;

revoke all on function app_private.upsert_relational_queue_patient(date,bigint,jsonb) from public,anon,authenticated;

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
    select coalesce(d.version,0) into v_version from app_private.favmed_queue_day_versions d where d.service_day=v_today;
    return jsonb_build_object('version',coalesce(v_version,0),'updated_at',now(),'changed',false);
  end if;

  insert into app_private.favmed_queue_day_versions(service_day,version,updated_at,updated_by)
  values(v_today,0,now(),auth.uid()) on conflict(service_day) do nothing;
  update app_private.favmed_queue_day_versions
     set version=version+1,updated_at=now(),updated_by=auth.uid()
   where service_day=v_today returning version into v_version;

  return jsonb_build_object('version',coalesce(v_version,0),'updated_at',now(),'changed',true);
end;
$function$
;

revoke all on function app_private.favmed_update_relational_queue_patients(jsonb) from public,anon,authenticated;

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
    select coalesce(d.version,0) into v_version from app_private.favmed_queue_day_versions d where d.service_day=v_today;
    return jsonb_build_object('version',coalesce(v_version,0),'updated_at',now(),'changed',false);
  end if;

  insert into app_private.favmed_queue_day_versions(service_day,version,updated_at,updated_by)
  values(v_today,0,now(),auth.uid()) on conflict(service_day) do nothing;
  update app_private.favmed_queue_day_versions
     set version=version+1,updated_at=now(),updated_by=auth.uid()
   where service_day=v_today returning version into v_version;

  return jsonb_build_object('version',coalesce(v_version,0),'updated_at',now(),'changed',true);
end;
$function$
;

revoke all on function app_private.favmed_update_relational_queue_patients(uuid,jsonb) from public,anon;
grant execute on function app_private.favmed_update_relational_queue_patients(uuid,jsonb) to authenticated;

drop function if exists public.favmed_update_relational_queue_patients(jsonb);
CREATE OR REPLACE FUNCTION public.favmed_update_relational_queue_patients(p_operation_id uuid, p_changes jsonb)
 RETURNS jsonb
 LANGUAGE sql
 SET search_path TO ''
AS $function$
  select app_private.favmed_update_relational_queue_patients(p_operation_id,p_changes);
$function$
;

revoke all on function public.favmed_update_relational_queue_patients(uuid,jsonb) from public,anon;
grant execute on function public.favmed_update_relational_queue_patients(uuid,jsonb) to authenticated;
