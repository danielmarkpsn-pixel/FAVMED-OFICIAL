-- Enforce the professional attendance workflow at the database layer.
-- Reception and master updates remain unaffected; professional RPC writes cannot skip steps.
create or replace function app_private.favmed_validate_professional_queue_transitions()
returns trigger
language plpgsql
security definer
set search_path to 'pg_catalog'
as $function$
declare
  v_role text;
  v_old_patient jsonb;
  v_new_patient jsonb;
  v_old_states jsonb;
  v_new_states jsonb;
  v_service text;
  v_old_status text;
  v_new_status text;
begin
  select p.role into v_role
    from public.profiles p
   where p.id = auth.uid() and p.active = true;

  if coalesce(v_role, '') <> 'profissional' then
    return new;
  end if;

  for v_old_patient in
    select value from jsonb_array_elements(coalesce(old.queue, '[]'::jsonb))
  loop
    select value into v_new_patient
      from jsonb_array_elements(coalesce(new.queue, '[]'::jsonb))
     where value->>'id' = v_old_patient->>'id'
     limit 1;

    if v_new_patient is null then
      raise exception 'Profissional não pode remover pacientes da fila' using errcode = '42501';
    end if;

    v_old_states := case when jsonb_typeof(v_old_patient->'serviceStates') = 'object'
                         then v_old_patient->'serviceStates' else '{}'::jsonb end;
    v_new_states := case when jsonb_typeof(v_new_patient->'serviceStates') = 'object'
                         then v_new_patient->'serviceStates' else '{}'::jsonb end;

    for v_service in
      select k from jsonb_object_keys(v_old_states) as old_keys(k)
      union
      select k from jsonb_object_keys(v_new_states) as new_keys(k)
    loop
      v_old_status := coalesce(
        v_old_states->v_service->>'status',
        case
          when v_old_patient->>'status' = 'Atendido' then 'Liberado'
          when v_old_patient->>'status' = 'Chamado'
               and v_old_patient->>'calledService' = v_service then 'Chamado'
          else 'Aguardando'
        end
      );
      v_new_status := coalesce(
        v_new_states->v_service->>'status',
        case
          when v_new_patient->>'status' = 'Atendido' then 'Liberado'
          when v_new_patient->>'status' = 'Chamado'
               and v_new_patient->>'calledService' = v_service then 'Chamado'
          else 'Aguardando'
        end
      );

      if v_old_status = v_new_status then
        continue;
      end if;

      if not (
        (v_old_status = 'Aguardando' and v_new_status = 'Chamado')
        or (v_old_status = 'Chamado' and v_new_status in ('Atendendo', 'Aguardando'))
        or (v_old_status = 'Atendendo' and v_new_status = 'Liberado')
      ) then
        raise exception 'Transição inválida do atendimento: % -> % (serviço %)', v_old_status, v_new_status, v_service
          using errcode = '42501';
      end if;
    end loop;
  end loop;

  for v_new_patient in
    select value from jsonb_array_elements(coalesce(new.queue, '[]'::jsonb))
  loop
    if not exists (
      select 1
        from jsonb_array_elements(coalesce(old.queue, '[]'::jsonb)) as old_rows(value)
       where old_rows.value->>'id' = v_new_patient->>'id'
    ) then
      raise exception 'Profissional não pode cadastrar pacientes na fila' using errcode = '42501';
    end if;
  end loop;

  return new;
end;
$function$;

revoke all on function app_private.favmed_validate_professional_queue_transitions() from public, anon, authenticated;

drop trigger if exists favmed_validate_professional_queue_transitions on app_private.favmed_queue_days;
create trigger favmed_validate_professional_queue_transitions
before update on app_private.favmed_queue_days
for each row execute function app_private.favmed_validate_professional_queue_transitions();
