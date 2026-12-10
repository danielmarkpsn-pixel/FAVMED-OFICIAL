-- FAVMED relational queue shadow schema.
-- This migration is intentionally NOT applied to Supabase production.
-- It creates an isolated relational target and an explicit, idempotent backfill
-- routine. Legacy JSON tables and all production workflows remain untouched.

create table if not exists app_private.favmed_queue_day_versions (
  service_day date primary key,
  version bigint not null default 0,
  updated_at timestamptz not null default now(),
  updated_by uuid
);

create table if not exists app_private.favmed_queue_entries (
  id uuid primary key default gen_random_uuid(),
  service_day date not null,
  source_patient_id text not null,
  queue_position bigint not null,
  patient_name text,
  cpf text,
  birth_date text,
  company text,
  insurance text,
  insurance_id text,
  job text,
  document jsonb,
  status text,
  priority boolean not null default false,
  created_epoch_ms bigint,
  called_at_epoch_ms bigint,
  attending_at_epoch_ms bigint,
  attended_at_epoch_ms bigint,
  released_at_epoch_ms bigint,
  exit_time text,
  aso_pending boolean,
  aso_completed boolean,
  aso_completed_at_epoch_ms bigint,
  reception_call jsonb,
  original_payload jsonb not null,
  source_updated_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint favmed_queue_entries_source_day_uq unique(service_day, source_patient_id)
);

create index if not exists favmed_queue_entries_day_status_position_idx
  on app_private.favmed_queue_entries(service_day, status, queue_position);
create index if not exists favmed_queue_entries_day_cpf_idx
  on app_private.favmed_queue_entries(service_day, cpf);

create table if not exists app_private.favmed_queue_entry_services (
  id uuid primary key default gen_random_uuid(),
  queue_entry_id uuid not null references app_private.favmed_queue_entries(id) on delete cascade,
  service_name text not null,
  room_name text,
  service_position integer not null default 0,
  status text not null default 'Aguardando',
  call_label text,
  updated_epoch_ms bigint,
  original_state jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint favmed_queue_entry_services_entry_position_uq unique(queue_entry_id, service_position)
);

create index if not exists favmed_queue_entry_services_room_status_idx
  on app_private.favmed_queue_entry_services(room_name, status, updated_at);
create index if not exists favmed_queue_entry_services_entry_status_idx
  on app_private.favmed_queue_entry_services(queue_entry_id, status);

create table if not exists app_private.favmed_queue_entry_exams (
  id uuid primary key default gen_random_uuid(),
  queue_entry_id uuid not null references app_private.favmed_queue_entries(id) on delete cascade,
  room_name text not null,
  exam_name text not null,
  exam_position integer not null default 0,
  created_at timestamptz not null default now(),
  constraint favmed_queue_entry_exams_entry_room_position_uq
    unique(queue_entry_id, room_name, exam_position)
);

create index if not exists favmed_queue_entry_exams_room_name_idx
  on app_private.favmed_queue_entry_exams(room_name, exam_name);

create table if not exists app_private.favmed_queue_entry_types (
  id uuid primary key default gen_random_uuid(),
  queue_entry_id uuid not null references app_private.favmed_queue_entries(id) on delete cascade,
  exam_type text not null,
  type_position integer not null default 0,
  created_at timestamptz not null default now(),
  constraint favmed_queue_entry_types_entry_position_uq
    unique(queue_entry_id, type_position)
);

create table if not exists app_private.favmed_queue_backfill_runs (
  run_id uuid primary key default gen_random_uuid(),
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  source_days integer not null default 0,
  source_entries integer not null default 0,
  inserted_entries integer not null default 0,
  inserted_services integer not null default 0,
  inserted_exams integer not null default 0,
  inserted_types integer not null default 0,
  status text not null default 'running',
  details jsonb not null default '{}'::jsonb
);

-- Private schema objects are not exposed directly through PostgREST.
alter table app_private.favmed_queue_day_versions enable row level security;
alter table app_private.favmed_queue_entries enable row level security;
alter table app_private.favmed_queue_entry_services enable row level security;
alter table app_private.favmed_queue_entry_exams enable row level security;
alter table app_private.favmed_queue_entry_types enable row level security;
alter table app_private.favmed_queue_backfill_runs enable row level security;

drop policy if exists favmed_queue_day_versions_deny_direct_access on app_private.favmed_queue_day_versions;
create policy favmed_queue_day_versions_deny_direct_access
  on app_private.favmed_queue_day_versions for all to public
  using (false) with check (false);
drop policy if exists favmed_queue_entries_deny_direct_access on app_private.favmed_queue_entries;
create policy favmed_queue_entries_deny_direct_access
  on app_private.favmed_queue_entries for all to public
  using (false) with check (false);
drop policy if exists favmed_queue_entry_services_deny_direct_access on app_private.favmed_queue_entry_services;
create policy favmed_queue_entry_services_deny_direct_access
  on app_private.favmed_queue_entry_services for all to public
  using (false) with check (false);
drop policy if exists favmed_queue_entry_exams_deny_direct_access on app_private.favmed_queue_entry_exams;
create policy favmed_queue_entry_exams_deny_direct_access
  on app_private.favmed_queue_entry_exams for all to public
  using (false) with check (false);
drop policy if exists favmed_queue_entry_types_deny_direct_access on app_private.favmed_queue_entry_types;
create policy favmed_queue_entry_types_deny_direct_access
  on app_private.favmed_queue_entry_types for all to public
  using (false) with check (false);
drop policy if exists favmed_queue_backfill_runs_deny_direct_access on app_private.favmed_queue_backfill_runs;
create policy favmed_queue_backfill_runs_deny_direct_access
  on app_private.favmed_queue_backfill_runs for all to public
  using (false) with check (false);

revoke all on app_private.favmed_queue_day_versions from public, anon, authenticated;
revoke all on app_private.favmed_queue_entries from public, anon, authenticated;
revoke all on app_private.favmed_queue_entry_services from public, anon, authenticated;
revoke all on app_private.favmed_queue_entry_exams from public, anon, authenticated;
revoke all on app_private.favmed_queue_entry_types from public, anon, authenticated;
revoke all on app_private.favmed_queue_backfill_runs from public, anon, authenticated;

create or replace function app_private.favmed_backfill_queue_json_to_relational()
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog'
as $function$
declare
  v_run_id uuid;
  v_days integer := 0;
  v_entries integer := 0;
  v_services integer := 0;
  v_exams integer := 0;
  v_types integer := 0;
  v_inserted integer := 0;
begin
  -- Deliberately callable only by database owners/service_role during preview.
  insert into app_private.favmed_queue_backfill_runs(status)
  values ('running') returning run_id into v_run_id;

  insert into app_private.favmed_queue_day_versions(service_day, version, updated_at, updated_by)
  select d.service_day, coalesce(s.version,0), coalesce(d.updated_at,now()), d.updated_by
    from app_private.favmed_queue_days d
    left join app_private.favmed_queue_state s on s.singleton = true
  on conflict (service_day) do nothing;
  get diagnostics v_days = row_count;

  with source_rows as (
    select d.service_day, e.ordinality as queue_position, e.value as payload
      from app_private.favmed_queue_days d
      cross join lateral jsonb_array_elements(
        case when jsonb_typeof(d.queue) = 'array' then d.queue else '[]'::jsonb end
      ) with ordinality e(value, ordinality)
  ), inserted as (
    insert into app_private.favmed_queue_entries(
      service_day, source_patient_id, queue_position,
      patient_name, cpf, birth_date, company, insurance, insurance_id, job,
      document, status, priority, created_epoch_ms, called_at_epoch_ms,
      attending_at_epoch_ms, attended_at_epoch_ms, released_at_epoch_ms,
      exit_time, aso_pending, aso_completed, aso_completed_at_epoch_ms,
      reception_call, original_payload
    )
    select
      service_day,
      coalesce(nullif(payload->>'id',''), 'legacy-' || service_day::text || '-' || queue_position::text),
      queue_position,
      payload->>'name', payload->>'cpf', payload->>'birthDate',
      payload->>'company', payload->>'insurance', payload->>'insuranceId',
      payload->>'job', payload->'document', payload->>'status',
      coalesce((payload->>'priority')::boolean,false),
      case when (payload->>'created') ~ '^[0-9]+$' then (payload->>'created')::bigint end,
      case when (payload->>'calledAt') ~ '^[0-9]+$' then (payload->>'calledAt')::bigint end,
      case when (payload->>'attendingAt') ~ '^[0-9]+$' then (payload->>'attendingAt')::bigint end,
      case when (payload->>'attendedAt') ~ '^[0-9]+$' then (payload->>'attendedAt')::bigint end,
      case when (payload->>'releasedAt') ~ '^[0-9]+$' then (payload->>'releasedAt')::bigint end,
      payload->>'exitTime',
      case when payload ? 'asoPending' and jsonb_typeof(payload->'asoPending')='boolean'
           then (payload->>'asoPending')::boolean end,
      case when payload ? 'asoCompleted' and jsonb_typeof(payload->'asoCompleted')='boolean'
           then (payload->>'asoCompleted')::boolean end,
      case when (payload->>'asoCompletedAt') ~ '^[0-9]+$' then (payload->>'asoCompletedAt')::bigint end,
      payload->'receptionCall', payload
    from source_rows
    on conflict (service_day, source_patient_id) do nothing
    returning 1
  )
  select count(*) into v_inserted from inserted;
  v_entries := v_inserted;

  with service_source as (
    select e.id as entry_id, e.original_payload, s.service_name, s.service_position
      from app_private.favmed_queue_entries e
      cross join lateral (
        select value as service_name, ordinality::integer as service_position
          from jsonb_array_elements_text(
            case when jsonb_typeof(e.original_payload->'services')='array'
                 then e.original_payload->'services'
                 when nullif(e.original_payload->>'service','') is not null
                 then jsonb_build_array(e.original_payload->>'service')
                 else '[]'::jsonb end
          ) with ordinality
      ) s
  ), service_rows as (
    select ss.entry_id, ss.service_name, ss.service_position,
           coalesce(ss.original_payload->'serviceStates'->ss.service_name,'{}'::jsonb) as state,
           coalesce(
             ss.original_payload->'rooms'->>(ss.service_position-1),
             ss.original_payload->>'room'
           ) as room_name
      from service_source ss
  ), inserted as (
    insert into app_private.favmed_queue_entry_services(
      queue_entry_id, service_name, room_name, service_position,
      status, call_label, updated_epoch_ms, original_state
    )
    select entry_id, service_name, room_name, service_position,
           coalesce(nullif(state->>'status',''), 'Aguardando'),
           state->>'callLabel',
           case when (state->>'updatedAt') ~ '^[0-9]+
    on conflict (queue_entry_id, service_position) do nothing
    returning 1
  )
  select count(*) into v_services from inserted;

  with exam_source as (
    select e.id as entry_id, room.key as room_name, exam.value as exam_name,
           exam.ordinality::integer as exam_position
      from app_private.favmed_queue_entries e
      cross join lateral jsonb_each(
        case when jsonb_typeof(e.original_payload->'examsByRoom')='object'
             then e.original_payload->'examsByRoom' else '{}'::jsonb end
      ) room
      cross join lateral jsonb_array_elements_text(
        case when jsonb_typeof(room.value)='array' then room.value else '[]'::jsonb end
      ) with ordinality exam(value, ordinality)
  ), inserted as (
    insert into app_private.favmed_queue_entry_exams(queue_entry_id,room_name,exam_name,exam_position)
    select entry_id, room_name, exam_name, exam_position from exam_source
    on conflict (queue_entry_id, room_name, exam_position) do nothing
    returning 1
  )
  select count(*) into v_exams from inserted;

  with type_source as (
    select e.id as entry_id, t.value as exam_type, t.ordinality::integer as type_position
      from app_private.favmed_queue_entries e
      cross join lateral jsonb_array_elements_text(
        case when jsonb_typeof(e.original_payload->'examTypes')='array'
             then e.original_payload->'examTypes' else '[]'::jsonb end
      ) with ordinality t(value, ordinality)
  ), inserted as (
    insert into app_private.favmed_queue_entry_types(queue_entry_id,exam_type,type_position)
    select entry_id, exam_type, type_position from type_source
    on conflict (queue_entry_id, type_position) do nothing
    returning 1
  )
  select count(*) into v_types from inserted;

  update app_private.favmed_queue_backfill_runs
     set finished_at = now(), source_days = v_days,
         source_entries = (select coalesce(sum(jsonb_array_length(queue)),0)::integer from app_private.favmed_queue_days),
         inserted_entries = v_entries, inserted_services = v_services,
         inserted_exams = v_exams, inserted_types = v_types,
         status = 'completed',
         details = jsonb_build_object(
           'mode','insert-only-idempotent',
           'legacy_json_untouched',true,
           'source_table','app_private.favmed_queue_days'
         )
   where run_id = v_run_id;

  return jsonb_build_object(
    'run_id',v_run_id,'days',v_days,'entries_inserted',v_entries,
    'services_inserted',v_services,'exams_inserted',v_exams,
    'exam_types_inserted',v_types,'status','completed'
  );
exception when others then
  if v_run_id is not null then
    update app_private.favmed_queue_backfill_runs
       set finished_at=now(), status='failed',
           details=jsonb_build_object('error',sqlstate,'message',sqlerrm)
     where run_id=v_run_id;
  end if;
  raise;
end;
$function$;

revoke all on function app_private.favmed_backfill_queue_json_to_relational() from public, anon, authenticated;

comment on table app_private.favmed_queue_entries is
  'Shadow relational queue entries. Legacy JSON remains authoritative until explicit cutover.';
comment on table app_private.favmed_queue_entry_services is
  'One row per service per queue entry; independent row-level transition target.';
comment on table app_private.favmed_queue_entry_exams is
  'Lossless ordered exam selections by room for each queue entry.';
comment on function app_private.favmed_backfill_queue_json_to_relational() is
  'Idempotent insert-only backfill from legacy queue JSON. Not granted to API roles; run only in isolated preview after backup.';
 then (state->>'updatedAt')::bigint end,
           case
             when state ? 'status' then state
             else state || jsonb_build_object(
               '_migration_state_missing', true,
               '_source_patient_status', original_payload->>'status',
               '_migration_status_default', 'Aguardando'
             )
           end
      from service_rows
    on conflict (queue_entry_id, service_position) do nothing
    returning 1
  )
  select count(*) into v_services from inserted;

  with exam_source as (
    select e.id as entry_id, room.key as room_name, exam.value as exam_name,
           exam.ordinality::integer as exam_position
      from app_private.favmed_queue_entries e
      cross join lateral jsonb_each(
        case when jsonb_typeof(e.original_payload->'examsByRoom')='object'
             then e.original_payload->'examsByRoom' else '{}'::jsonb end
      ) room
      cross join lateral jsonb_array_elements_text(
        case when jsonb_typeof(room.value)='array' then room.value else '[]'::jsonb end
      ) with ordinality exam(value, ordinality)
  ), inserted as (
    insert into app_private.favmed_queue_entry_exams(queue_entry_id,room_name,exam_name,exam_position)
    select entry_id, room_name, exam_name, exam_position from exam_source
    on conflict (queue_entry_id, room_name, exam_position) do nothing
    returning 1
  )
  select count(*) into v_exams from inserted;

  with type_source as (
    select e.id as entry_id, t.value as exam_type, t.ordinality::integer as type_position
      from app_private.favmed_queue_entries e
      cross join lateral jsonb_array_elements_text(
        case when jsonb_typeof(e.original_payload->'examTypes')='array'
             then e.original_payload->'examTypes' else '[]'::jsonb end
      ) with ordinality t(value, ordinality)
  ), inserted as (
    insert into app_private.favmed_queue_entry_types(queue_entry_id,exam_type,type_position)
    select entry_id, exam_type, type_position from type_source
    on conflict (queue_entry_id, type_position) do nothing
    returning 1
  )
  select count(*) into v_types from inserted;

  update app_private.favmed_queue_backfill_runs
     set finished_at = now(), source_days = v_days,
         source_entries = (select coalesce(sum(jsonb_array_length(queue)),0)::integer from app_private.favmed_queue_days),
         inserted_entries = v_entries, inserted_services = v_services,
         inserted_exams = v_exams, inserted_types = v_types,
         status = 'completed',
         details = jsonb_build_object(
           'mode','insert-only-idempotent',
           'legacy_json_untouched',true,
           'source_table','app_private.favmed_queue_days'
         )
   where run_id = v_run_id;

  return jsonb_build_object(
    'run_id',v_run_id,'days',v_days,'entries_inserted',v_entries,
    'services_inserted',v_services,'exams_inserted',v_exams,
    'exam_types_inserted',v_types,'status','completed'
  );
exception when others then
  if v_run_id is not null then
    update app_private.favmed_queue_backfill_runs
       set finished_at=now(), status='failed',
           details=jsonb_build_object('error',sqlstate,'message',sqlerrm)
     where run_id=v_run_id;
  end if;
  raise;
end;
$function$;

revoke all on function app_private.favmed_backfill_queue_json_to_relational() from public, anon, authenticated;

comment on table app_private.favmed_queue_entries is
  'Shadow relational queue entries. Legacy JSON remains authoritative until explicit cutover.';
comment on table app_private.favmed_queue_entry_services is
  'One row per service per queue entry; independent row-level transition target.';
comment on table app_private.favmed_queue_entry_exams is
  'Lossless ordered exam selections by room for each queue entry.';
comment on function app_private.favmed_backfill_queue_json_to_relational() is
  'Idempotent insert-only backfill from legacy queue JSON. Not granted to API roles; run only in isolated preview after backup.';
