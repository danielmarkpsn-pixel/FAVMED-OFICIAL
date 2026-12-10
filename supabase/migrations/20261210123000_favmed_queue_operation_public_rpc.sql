-- Expose the internal queue command through the PostgREST public schema.
create or replace function public.favmed_apply_queue_operation(
  p_operation_id uuid,
  p_patient_id text,
  p_service text,
  p_action text,
  p_call_label text default null
)
returns jsonb
language sql
security definer
set search_path to 'pg_catalog'
as $function$
  select app_private.favmed_apply_queue_operation(
    p_operation_id, p_patient_id, p_service, p_action, p_call_label
  );
$function$;

revoke all on function public.favmed_apply_queue_operation(uuid,text,text,text,text) from public, anon;
grant execute on function public.favmed_apply_queue_operation(uuid,text,text,text,text) to authenticated;
