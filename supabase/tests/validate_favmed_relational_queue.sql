-- Run only in an isolated preview database AFTER applying
-- 20261210140000_favmed_relational_queue_shadow_schema.sql and executing
-- app_private.favmed_backfill_queue_json_to_relational().
-- This script is read-only and intentionally emits aggregate results only.

with source_rows as (
  select d.service_day, e.value as payload
  from app_private.favmed_queue_days d
  cross join lateral jsonb_array_elements(
    case when jsonb_typeof(d.queue)='array' then d.queue else '[]'::jsonb end
  ) e(value)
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
          'legacy-'||s.service_day::text||'-'||(
            select count(*) from source_rows s2
            where s2.service_day=s.service_day
              and s2.payload=s.payload
          )::text)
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
