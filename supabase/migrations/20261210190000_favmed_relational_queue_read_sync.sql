-- Relational queue read path and JSON-to-relational compatibility bridge.
-- The existing JSON writer remains authoritative during this preview phase.
-- Read RPCs are built only from normalized relational columns/child tables.

create table if not exists app_private.favmed_queue_entry_exam_rooms (
  id uuid primary key default gen_random_uuid(),
  queue_entry_id uuid not null references app_private.favmed_queue_entries(id) on delete cascade,
  room_name text not null,
  room_position integer not null default 0,
  created_at timestamptz not null default now(),
  constraint favmed_queue_entry_exam_rooms_entry_position_uq unique(queue_entry_id,room_position),
  constraint favmed_queue_entry_exam_rooms_entry_room_uq unique(queue_entry_id,room_name)
);
create index if not exists favmed_queue_entry_exam_rooms_entry_idx
  on app_private.favmed_queue_entry_exam_rooms(queue_entry_id,room_position);
alter table app_private.favmed_queue_entry_exam_rooms enable row level security;
drop policy if exists favmed_queue_entry_exam_rooms_deny_direct_access on app_private.favmed_queue_entry_exam_rooms;
create policy favmed_queue_entry_exam_rooms_deny_direct_access
  on app_private.favmed_queue_entry_exam_rooms for all to public using(false) with check(false);
revoke all on app_private.favmed_queue_entry_exam_rooms from public,anon,authenticated;

insert into app_private.favmed_queue_entry_exam_rooms(queue_entry_id,room_name,room_position)
select e.id,r.key,row_number() over(partition by e.id order by r.key)::integer
from app_private.favmed_queue_entries e
cross join lateral jsonb_object_keys(
  case when jsonb_typeof(e.original_payload->'examsByRoom')='object'
       then e.original_payload->'examsByRoom' else '{}'::jsonb end
) r(key)
on conflict(queue_entry_id,room_name) do nothing;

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

  select coalesce(d.version,0) into v_version
    from app_private.favmed_queue_day_versions d
   where d.service_day=v_requested_day;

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
      jsonb_build_object(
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
        'priority',e.priority,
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
      ) || case when e.reception_call is not null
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

CREATE OR REPLACE FUNCTION public.favmed_get_relational_queue(p_public boolean DEFAULT false, p_day text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select app_private.favmed_get_relational_queue(p_public,p_day);
$function$
;

revoke all on function public.favmed_get_relational_queue(boolean,text) from public;
grant execute on function public.favmed_get_relational_queue(boolean,text) to anon,authenticated;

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
  select coalesce(d.version,0) into v_version
    from app_private.favmed_queue_day_versions d
   where d.service_day=app_private.favmed_local_day();
  return coalesce(v_version,0);
end;
$function$
;

revoke all on function app_private.favmed_get_relational_queue_version() from public,anon,authenticated;
grant execute on function app_private.favmed_get_relational_queue_version() to authenticated;

CREATE OR REPLACE FUNCTION public.favmed_get_relational_queue_version()
 RETURNS bigint
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  select app_private.favmed_get_relational_queue_version();
$function$
;

revoke all on function public.favmed_get_relational_queue_version() from public,anon;
grant execute on function public.favmed_get_relational_queue_version() to authenticated;

CREATE OR REPLACE FUNCTION app_private.capture_relational_finance_from_child()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
begin
  if current_setting('app.favmed_sync_from_json',true)='on' then return new; end if;
  if tg_table_name='favmed_queue_entry_services' then
    perform app_private.capture_finance_events_from_relational_entry(new.queue_entry_id);
  elsif tg_table_name='favmed_queue_entry_exams' then
    perform app_private.capture_finance_events_from_relational_entry(new.queue_entry_id);
  elsif tg_table_name='favmed_queue_entry_types' then
    update public.favmed_finance_exam_events ev
       set attendance_name=(
         select string_agg(t.exam_type, ', ' order by t.type_position)
         from app_private.favmed_queue_entry_types t
         where t.queue_entry_id=new.queue_entry_id
       )
     where ev.patient_key=(
       select coalesce(nullif(e.source_patient_id,''),nullif(e.cpf,''),nullif(e.patient_name,''))
       from app_private.favmed_queue_entries e where e.id=new.queue_entry_id
     )
       and ev.service_day=(select e.service_day from app_private.favmed_queue_entries e where e.id=new.queue_entry_id);
  end if;
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION app_private.capture_relational_finance_from_entry()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
begin
  if current_setting('app.favmed_sync_from_json',true)='on' then return new; end if;
  perform app_private.capture_finance_events_from_relational_entry(new.id);
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION app_private.remove_reversed_sala5_finance_events_from_relational_entry()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare
  v_patient_key text;
begin
  if current_setting('app.favmed_sync_from_json',true)='on' then return new; end if;
  if old.aso_completed is distinct from true or new.aso_completed is distinct from false then
    return new;
  end if;
  v_patient_key := coalesce(nullif(new.source_patient_id,''),nullif(new.cpf,''),nullif(new.patient_name,''));
  if v_patient_key is null then return new; end if;

  delete from public.favmed_finance_exam_events ev
  using app_private.favmed_queue_entry_exams ex
  where ex.queue_entry_id=new.id
    and ex.room_name ~* '^Sala[[:space:]]*5([[:space:]]|$)'
    and ev.source_key=md5(concat_ws('|',new.service_day::text,v_patient_key,ex.room_name,ex.exam_name));
  return new;
end;
$function$
;

revoke all on function app_private.capture_relational_finance_from_child() from public,anon,authenticated;
revoke all on function app_private.capture_relational_finance_from_entry() from public,anon,authenticated;
revoke all on function app_private.remove_reversed_sala5_finance_events_from_relational_entry() from public,anon,authenticated;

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
begin
  perform set_config('app.favmed_sync_from_json','on',true);

  for v_item in
    select q.value payload,q.ordinality::bigint position
      from jsonb_array_elements(case when jsonb_typeof(new.queue)='array' then new.queue else '[]'::jsonb end)
        with ordinality q(value,ordinality)
  loop
    v_payload := v_item.payload;
    v_patient_id := coalesce(nullif(v_payload->>'id',''),'legacy-'||new.service_day::text||'-'||v_item.position::text);
    v_previous := null;
    v_previous_position := null;

    if tg_op='UPDATE' then
      select old_row.value,old_row.ordinality into v_previous,v_previous_position
        from jsonb_array_elements(case when jsonb_typeof(old.queue)='array' then old.queue else '[]'::jsonb end)
          with ordinality old_row(value,ordinality)
       where coalesce(nullif(old_row.value->>'id',''),'legacy-'||old.service_day::text||'-'||old_row.ordinality::text)=v_patient_id
       limit 1;
    end if;

    if v_previous is not distinct from v_payload and v_previous_position is not distinct from v_item.position then
      continue;
    end if;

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
      exit_time,aso_pending,aso_completed,aso_completed_at_epoch_ms,reception_call,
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
      v_payload->'receptionCall',v_payload,now(),now(),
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

  delete from app_private.favmed_queue_entries e
   where e.service_day=new.service_day
     and not exists(
       select 1 from jsonb_array_elements(case when jsonb_typeof(new.queue)='array' then new.queue else '[]'::jsonb end)
         with ordinality q(value,ordinality)
       where coalesce(nullif(q.value->>'id',''),'legacy-'||new.service_day::text||'-'||q.ordinality::text)=e.source_patient_id
     );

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
drop trigger if exists favmed_sync_relational_queue_from_json on app_private.favmed_queue_days;
create trigger favmed_sync_relational_queue_from_json
after insert or update of queue on app_private.favmed_queue_days
for each row execute function app_private.sync_relational_queue_from_json_day();

comment on table app_private.favmed_queue_entry_exam_rooms is
  'Preserves all examsByRoom keys, including rooms whose exam selection is an empty array.';
comment on function app_private.favmed_get_relational_queue(boolean,text) is
  'Builds the staff/public queue projection only from normalized relational queue tables.';
comment on function app_private.sync_relational_queue_from_json_day() is
  'Temporary compatibility bridge: mirrors changed legacy JSON queue patients into relational shadow tables until application cutover.';
