-- Keep relational RPC entry points private-schema safe without exposing app_private.
-- SECURITY DEFINER runs as postgres; the explicit session guard preserves the
-- fresh-login requirement while the schema remains inaccessible to API roles.

create or replace function public.favmed_apply_relational_queue_operation(
  p_operation_id uuid,
  p_patient_id text,
  p_service text,
  p_action text,
  p_call_label text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
begin
  perform app_private.favmed_assert_current_auth_session();
  return app_private.favmed_apply_relational_queue_operation(
    p_operation_id, p_patient_id, p_service, p_action, p_call_label
  );
end;
$function$;

create or replace function public.favmed_update_relational_queue_patients(
  p_operation_id uuid,
  p_changes jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
begin
  perform app_private.favmed_assert_current_auth_session();
  return app_private.favmed_update_relational_queue_patients(p_operation_id, p_changes);
end;
$function$;

create or replace function public.favmed_get_relational_queue_version()
returns bigint
language plpgsql
stable
security definer
set search_path = ''
as $function$
begin
  perform app_private.favmed_assert_current_auth_session();
  return app_private.favmed_get_relational_queue_version();
end;
$function$;

revoke execute on function app_private.favmed_update_queue_patients(jsonb) from public, anon, authenticated;
revoke execute on function app_private.favmed_update_queue_patient(text,jsonb,jsonb) from public, anon, authenticated;
revoke execute on function app_private.favmed_apply_queue_operation(uuid,text,text,text,text) from public, anon, authenticated;

grant execute on function public.favmed_apply_relational_queue_operation(uuid,text,text,text,text) to authenticated;
grant execute on function public.favmed_update_relational_queue_patients(uuid,jsonb) to authenticated;
grant execute on function public.favmed_get_relational_queue_version() to authenticated;
