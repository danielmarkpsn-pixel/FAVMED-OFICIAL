-- Idempotent public wrapper for relational patient batch writes.
CREATE OR REPLACE FUNCTION app_private.favmed_update_relational_queue_patients(p_operation_id uuid, p_changes jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare
  v_request jsonb;
  v_inserted uuid;
  v_saved_actor uuid;
  v_saved_request jsonb;
  v_saved_result jsonb;
  v_result jsonb;
begin
  if p_operation_id is null then
    raise exception 'Identificador da operação é obrigatório' using errcode='22023';
  end if;
  v_request:=jsonb_build_object(
    'kind','relational_queue_batch',
    'changes_hash',md5(coalesce(p_changes::text,'null'))
  );
  insert into app_private.favmed_queue_relational_operations(operation_id,actor_id,request)
  values(p_operation_id,auth.uid(),v_request)
  on conflict(operation_id) do nothing
  returning operation_id into v_inserted;

  if v_inserted is null then
    select o.actor_id,o.request,o.result into v_saved_actor,v_saved_request,v_saved_result
      from app_private.favmed_queue_relational_operations o where o.operation_id=p_operation_id;
    if v_saved_actor is distinct from auth.uid() or v_saved_request is distinct from v_request then
      raise exception 'Chave de idempotência reutilizada com outra alteração' using errcode='22023';
    end if;
    if v_saved_result is null then
      raise exception 'Alteração ainda não confirmada; atualize a fila antes de tentar novamente' using errcode='55000';
    end if;
    return v_saved_result;
  end if;

  v_result:=app_private.favmed_update_relational_queue_patients(p_changes);
  update app_private.favmed_queue_relational_operations
     set result=v_result where operation_id=p_operation_id;
  return v_result;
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
