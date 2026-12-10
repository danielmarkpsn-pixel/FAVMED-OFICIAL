-- Avoid any synchronization work when an UPDATE leaves the JSON queue unchanged.
CREATE OR REPLACE FUNCTION app_private.sync_relational_queue_from_json_day()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare
  v_item record;
  v_payload jsonb;
  v_previous jsonb;
  v_previous_position bigint;
  v_patient_id text;
  v_entry_id uuid;
  v_state jsonb;
  v_state_present boolean;
  v_services jsonb;
  v_exams_by_room jsonb;
  v_exam_types jsonb;
  v_rooms jsonb;
  v_changed integer := 0;
  v_deleted integer := 0;
begin
  if tg_op='UPDATE' and new.queue is not distinct from old.queue then return new; end if;
  perform set_config('app.favmed_sync_from_json','on',true);

  for v_item in
    with new_items as materialized (
      select q.value payload,q.ordinality::bigint position,
        coalesce(nullif(q.value->>'id',''),'legacy-'||new.service_day::text||'-'||q.ordinality::text) patient_id
      from jsonb_array_elements(case when jsonb_typeof(new.queue)='array' then new.queue else '[]'::jsonb end)
        with ordinality q(value,ordinality)
    ),
    old_items as materialized (
      select q.value payload,q.ordinality::bigint position,
        coalesce(nullif(q.value->>'id',''),'legacy-'||old.service_day::text||'-'||q.ordinality::text) patient_id
      from jsonb_array_elements(
        case when tg_op='UPDATE' and jsonb_typeof(old.queue)='array' then old.queue else '[]'::jsonb end
      ) with ordinality q(value,ordinality)
    )
    select n.payload,n.position,n.patient_id,
           o.payload previous_payload,o.position previous_position
      from new_items n
      left join old_items o on o.patient_id=n.patient_id
     where n.payload is distinct from o.payload
        or n.position is distinct from o.position
     order by n.position
  loop
    v_payload := v_item.payload;
    v_patient_id := v_item.patient_id;
    v_previous := v_item.previous_payload;
    v_previous_position := v_item.previous_position;

    v_services := case
      when jsonb_typeof(v_payload->'services')='array' then v_payload->'services'
      when nullif(v_payload->>'service','') is not null then jsonb_build_array(v_payload->>'service')
      else '[]'::jsonb end;
    v_exams_by_room := case when jsonb_typeof(v_payload->'examsByRoom')='object'
      then v_payload->'examsByRoom' else '{}'::jsonb end;
    v_exam_types := case when jsonb_typeof(v_payload->'examTypes')='array'
      then v_payload->'examTypes' else '[]'::jsonb end;
    v_rooms := case when jsonb_typeof(v_payload->'rooms')='array'
      then v_payload->'rooms' else '[]'::jsonb end;

    insert into app_private.favmed_queue_entries(
      service_day,source_patient_id,queue_position,patient_name,cpf,birth_date,company,
      insurance,insurance_id,job,document,status,priority,created_epoch_ms,
      called_at_epoch_ms,attending_at_epoch_ms,attended_at_epoch_ms,released_at_epoch_ms,
      exit_time,aso_pending,aso_completed,aso_completed_at_epoch_ms,reception_call,priority_present,reception_call_present,
      original_payload,source_updated_at,updated_at,active_service,called_service,
      called_label,call_display_mode
    ) values (
      new.service_day,v_patient_id,v_item.position,v_payload->>'name',v_payload->>'cpf',
      v_payload->>'birthDate',v_payload->>'company',v_payload->>'insurance',
      v_payload->>'insuranceId',v_payload->>'job',v_payload->'document',v_payload->>'status',
      coalesce((v_payload->>'priority')::boolean,false),
      case when (v_payload->>'created') ~ '^[0-9]+$' then (v_payload->>'created')::bigint end,
      case when (v_payload->>'calledAt') ~ '^[0-9]+$' then (v_payload->>'calledAt')::bigint end,
      case when (v_payload->>'attendingAt') ~ '^[0-9]+$' then (v_payload->>'attendingAt')::bigint end,
      case when (v_payload->>'attendedAt') ~ '^[0-9]+$' then (v_payload->>'attendedAt')::bigint end,
      case when (v_payload->>'releasedAt') ~ '^[0-9]+$' then (v_payload->>'releasedAt')::bigint end,
      v_payload->>'exitTime',
      case when jsonb_typeof(v_payload->'asoPending')='boolean' then (v_payload->>'asoPending')::boolean end,
      case when jsonb_typeof(v_payload->'asoCompleted')='boolean' then (v_payload->>'asoCompleted')::boolean end,
      case when (v_payload->>'asoCompletedAt') ~ '^[0-9]+$' then (v_payload->>'asoCompletedAt')::bigint end,
      v_payload->'receptionCall',coalesce(v_payload ? 'priority',false),coalesce(v_payload ? 'receptionCall',false),v_payload,now(),now(),
      nullif(v_payload->>'activeService',''),nullif(v_payload->>'calledService',''),
      nullif(v_payload->>'calledLabel',''),nullif(v_payload->>'callDisplayMode','')
    )
    on conflict(service_day,source_patient_id) do update set
      queue_position=excluded.queue_position,patient_name=excluded.patient_name,cpf=excluded.cpf,
      birth_date=excluded.birth_date,company=excluded.company,insurance=excluded.insurance,
      insurance_id=excluded.insurance_id,job=excluded.job,document=excluded.document,
      status=excluded.status,priority=excluded.priority,created_epoch_ms=excluded.created_epoch_ms,
      called_at_epoch_ms=excluded.called_at_epoch_ms,attending_at_epoch_ms=excluded.attending_at_epoch_ms,
      attended_at_epoch_ms=excluded.attended_at_epoch_ms,released_at_epoch_ms=excluded.released_at_epoch_ms,
      exit_time=excluded.exit_time,aso_pending=excluded.aso_pending,aso_completed=excluded.aso_completed,
      aso_completed_at_epoch_ms=excluded.aso_completed_at_epoch_ms,reception_call=excluded.reception_call,
      priority_present=excluded.priority_present,reception_call_present=excluded.reception_call_present,
      original_payload=excluded.original_payload,source_updated_at=now(),updated_at=now(),
      active_service=excluded.active_service,called_service=excluded.called_service,
      called_label=excluded.called_label,call_display_mode=excluded.call_display_mode
    returning id into v_entry_id;

    insert into app_private.favmed_queue_entry_services(
      queue_entry_id,service_name,room_name,service_position,status,state_present,status_source,
      call_label,updated_epoch_ms,original_state,updated_at
    )
    select v_entry_id,s.value,
      coalesce(v_rooms->>((s.ordinality-1)::integer),v_payload->>'room'),
      s.ordinality::integer,
      coalesce(nullif(v_payload->'serviceStates'->s.value->>'status',''),'Aguardando'),
      coalesce(jsonb_typeof(v_payload->'serviceStates')='object' and (v_payload->'serviceStates') ? s.value,false),
      case when coalesce(jsonb_typeof(v_payload->'serviceStates')='object' and (v_payload->'serviceStates') ? s.value,false)
        then 'source' else 'source_missing_default_awaiting' end,
      v_payload->'serviceStates'->s.value->>'callLabel',
      case when (v_payload->'serviceStates'->s.value->>'updatedAt') ~ '^[0-9]+$'
        then (v_payload->'serviceStates'->s.value->>'updatedAt')::bigint end,
      v_payload->'serviceStates'->s.value,now()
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

    delete from app_private.favmed_queue_entry_exam_rooms r
     where r.queue_entry_id=v_entry_id
       and not (v_exams_by_room ? r.room_name);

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

    v_changed := v_changed + 1;
  end loop;

  with new_ids as materialized (
    select coalesce(nullif(q.value->>'id',''),'legacy-'||new.service_day::text||'-'||q.ordinality::text) patient_id
      from jsonb_array_elements(case when jsonb_typeof(new.queue)='array' then new.queue else '[]'::jsonb end)
        with ordinality q(value,ordinality)
  )
  delete from app_private.favmed_queue_entries e
   where e.service_day=new.service_day
     and not exists(select 1 from new_ids n where n.patient_id=e.source_patient_id);
  get diagnostics v_deleted = row_count;
  v_changed:=v_changed+v_deleted;

  if v_changed > 0 then
    insert into app_private.favmed_queue_day_versions(service_day,version,updated_at,updated_by)
    values(new.service_day,1,now(),auth.uid())
    on conflict(service_day) do update
      set version=app_private.favmed_queue_day_versions.version+1,
          updated_at=now(),updated_by=auth.uid();
  end if;
  return new;
end;
$function$
;
revoke all on function app_private.sync_relational_queue_from_json_day() from public,anon,authenticated;