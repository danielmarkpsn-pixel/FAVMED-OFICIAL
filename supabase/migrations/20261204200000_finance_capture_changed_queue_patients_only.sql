-- Avoid rescanning every completed patient when only one queue entry changes.
create or replace function app_private.capture_finance_exam_events_from_queue_days()
returns trigger language plpgsql security definer set search_path = pg_catalog
as $function$
declare v_changed_patients jsonb;
begin
  if tg_op='INSERT' then
    v_changed_patients:=coalesce(new.queue,'[]'::jsonb);
  else
    select coalesce(jsonb_agg(n.value),'[]'::jsonb) into v_changed_patients
    from jsonb_array_elements(coalesce(new.queue,'[]'::jsonb)) n(value)
    where not exists (
      select 1 from jsonb_array_elements(coalesce(old.queue,'[]'::jsonb)) o(value)
      where o.value->>'id'=n.value->>'id' and o.value=n.value
    );
  end if;
  perform app_private.capture_finance_events_from_queue(new.service_day,v_changed_patients);
  return new;
end;
$function$;
revoke all on function app_private.capture_finance_exam_events_from_queue_days() from public,anon,authenticated;