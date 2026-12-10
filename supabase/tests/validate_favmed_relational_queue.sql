-- Run only in an isolated preview database AFTER applying
-- 20261210140000_favmed_relational_queue_shadow_schema.sql and executing
-- app_private.favmed_backfill_queue_json_to_relational().
-- This script is read-only and intentionally emits aggregate results only.

with source_rows as (
  select d.service_day, e.ordinality as queue_position, e.value as payload
  from app_private.favmed_queue_days d
  cross join lateral jsonb_array_elements(
    case when jsonb_typeof(d.queue)='array' then d.queue else '[]'::jsonb end
  ) with ordinality e(value, ordinality)
), expected as (
  select
    count(*)::bigint as source_entries,
    count(*) filter(where jsonb_typeof(payload->'services')='array')::bigint as rows_with_service_array,
    coalesce(sum(case
      when jsonb_typeof(payload->'services')='array' then jsonb_array_length(payload->'services')
      when nullif(payload->>'service','') is not null then 1 else 0 end),0)::bigint as expected_services,
    coalesce(sum(case when jsonb_typeof(payload->'examTypes')='array'
      then jsonb_array_length(payload->'examTypes') else 0 end),0)::bigint as expected_exam_types,
    coalesce(sum(case when jsonb_typeof(payload->'examsByRoom')='object' then
      (select coalesce(sum(jsonb_array_length(v)),0)
       from jsonb_each(payload->'examsByRoom') x(k,v)
       where jsonb_typeof(v)='array')
      else 0 end),0)::bigint as expected_exams
  from source_rows
), actual as (
  select
    (select count(*) from app_private.favmed_queue_entries)::bigint as entries,
    (select count(*) from app_private.favmed_queue_entry_services)::bigint as services,
    (select count(*) from app_private.favmed_queue_entry_exams)::bigint as exams,
    (select count(*) from app_private.favmed_queue_entry_types)::bigint as exam_types,
    (select count(*) from source_rows s
      join app_private.favmed_queue_entries e
        on e.service_day=s.service_day
       and e.source_patient_id=coalesce(nullif(s.payload->>'id',''),
          'legacy-'||s.service_day::text||'-'||s.queue_position::text)
      where e.original_payload=s.payload)::bigint as exact_payload_matches
)
select
  expected.source_entries,
  actual.entries as relational_entries,
  expected.expected_services,
  actual.services as relational_services,
  expected.expected_exams,
  actual.exams as relational_exams,
  expected.expected_exam_types,
  actual.exam_types as relational_exam_types,
  actual.exact_payload_matches,
  (expected.source_entries=actual.entries
    and expected.expected_services=actual.services
    and expected.expected_exams=actual.exams
    and expected.expected_exam_types=actual.exam_types
    and expected.source_entries=actual.exact_payload_matches) as aggregate_parity
from expected cross join actual;

-- Per-day row counts; no patient data is returned.
select
  d.service_day,
  jsonb_array_length(d.queue)::bigint as json_entries,
  count(e.id)::bigint as relational_entries,
  jsonb_array_length(d.queue)=count(e.id) as day_entry_parity
from app_private.favmed_queue_days d
left join app_private.favmed_queue_entries e
  on e.service_day=d.service_day
group by d.service_day,d.queue
order by d.service_day;


-- Financial ledger preservation audit. Run before and after any future backfill;
-- do not compare this historical ledger as if it were a live projection of queue JSON.
select
  count(*)::bigint as december_events,
  count(distinct patient_key)::bigint as distinct_patients,
  count(distinct source_key)::bigint as distinct_source_keys,
  count(*) filter(where unit_amount is null)::bigint as events_without_unit_amount,
  count(*) filter(where total_amount is null)::bigint as events_without_total_amount,
  count(*) filter(where upper(exam_name)='TESTE')::bigint as test_named_events,
  (select count(*) from public.favmed_insurance_exam_prices)::bigint as configured_exam_prices,
  (select count(*) from public.favmed_insurance_exam_prices where active)::bigint as active_exam_prices
from public.favmed_finance_exam_events
where service_day >= date '2026-12-01'
  and service_day < date '2027-01-01';

select count(*)::bigint as duplicate_source_key_groups
from (
  select source_key
  from public.favmed_finance_exam_events
  where service_day >= date '2026-12-01'
    and service_day < date '2027-01-01'
  group by source_key
  having count(*) > 1
) duplicates;

-- The relational backfill must explicitly flag every service whose source
-- serviceStates object has no status; it must never infer completion from
-- the aggregate patient status.
with source_services as (
  select d.service_day, p.value->>'id' as source_patient_id,
         s.value as service_name,
         coalesce(p.value->'serviceStates'->(s.value), '{}'::jsonb) as state
  from app_private.favmed_queue_days d
  cross join lateral jsonb_array_elements(d.queue) p(value)
  cross join lateral jsonb_array_elements_text(
    case when jsonb_typeof(p.value->'services')='array'
         then p.value->'services' else '[]'::jsonb end
  ) s(value)
), expected as (
  select count(*)::bigint as services_without_source_status
  from source_services
  where nullif(state->>'status','') is null
), actual as (
  select count(*)::bigint as services_flagged_missing_status
  from app_private.favmed_queue_entry_services
  where status_source='user_assumption_all_exams_performed'
)
select expected.services_without_source_status,
       actual.services_flagged_missing_status,
       expected.services_without_source_status=actual.services_flagged_missing_status
         as missing_state_provenance_parity
from expected cross join actual;


-- Every service assigned by the explicit user assumption must be Liberado;
-- source-backed states must remain distinguishable from assumed states.
select
  count(*) filter(where status_source='user_assumption_all_exams_performed')::bigint as assumed_services,
  count(*) filter(where status_source='user_assumption_all_exams_performed' and status<>'Liberado')::bigint as assumed_services_not_released,
  count(*) filter(where status_source='source')::bigint as source_status_services
from app_private.favmed_queue_entry_services;
