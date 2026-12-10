-- Operation-based queue writes: idempotency and patient-scoped coordination.
-- Existing queue JSON and its finance/public/realtime triggers remain compatible.
create table if not exists app_private.favmed_queue_operations (
  operation_id uuid primary key,
  actor_id uuid not null,
  request jsonb not null,
  result jsonb,
  created_at timestamptz not null default now()
);
revoke all on table app_private.favmed_queue_operations from public, anon, authenticated;

create or replace function app_private.favmed_apply_queue_operation(
  p_operation_id uuid,
  p_patient_id text,
  p_service text,
  p_action text,
  p_call_label text default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog'
as $function$
declare
  v_role text;
  v_day date := app_private.favmed_local_day();
  v_request jsonb;
  v_inserted uuid;
  v_saved_request jsonb;
  v_saved_actor uuid;
  v_saved_result jsonb;
  v_queue jsonb;
  v_new_queue jsonb;
  v_patient jsonb;
  v_updated jsonb;
  v_states jsonb;
  v_state jsonb;
  v_status text;
  v_now bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_label text;
  v_total integer := 0;
  v_released integer := 0;
  v_has_active boolean := false;
  v_version bigint := 0;
  v_new_version bigint := 0;
  v_matches integer := 0;
  v_changed boolean := false;
  v_work_services jsonb;
begin
  if p_operation_id is null
     or nullif(btrim(p_patient_id), '') is null
     or nullif(btrim(p_service), '') is null
     or p_action not in ('call','repeat','attend','cancel','release') then
    raise exception 'Comando de atendimento inválido' using errcode = '22023';
  end if;

  select p.role into v_role
    from public.profiles p
   where p.id = auth.uid() and p.active = true;
  if coalesce(v_role, '') not in ('master','administrador','profissional') then
    raise exception 'Perfil sem permissão para executar comandos profissionais' using errcode = '42501';
  end if;

  v_request := jsonb_build_object(
    'patient_id', p_patient_id,
    'service', p_service,
    'action', p_action,
    'call_label', coalesce(p_call_label, '')
  );

  insert into app_private.favmed_queue_operations(operation_id, actor_id, request)
  values (p_operation_id, auth.uid(), v_request)
  on conflict (operation_id) do nothing
  returning operation_id into v_inserted;

  if v_inserted is null then
    select o.actor_id, o.request, o.result
      into v_saved_actor, v_saved_request, v_saved_result
      from app_private.favmed_queue_operations o
     where o.operation_id = p_operation_id;
    if v_saved_actor is distinct from auth.uid() or v_saved_request is distinct from v_request then
      raise exception 'Chave de idempotência reutilizada com outro comando' using errcode = '22023';
    end if;
    if v_saved_result is null then
      raise exception 'Comando ainda não confirmado; atualize a fila antes de tentar novamente' using errcode = '55000';
    end if;
    return v_saved_result;
  end if;

  -- Serialize only commands for the same patient/day. No global advisory lock.
  perform pg_advisory_xact_lock(hashtext('favmed_queue_patient'), hashtext(v_day::text || ':' || p_patient_id));

  select q.queue into v_queue
    from app_private.favmed_queue_days q
   where q.service_day = v_day
   for update;
  if v_queue is null then
    raise exception 'Fila do dia não encontrada. Atualize o painel.' using errcode = 'P0002';
  end if;

  select count(*) into v_matches
    from jsonb_array_elements(v_queue) q(value)
   where q.value->>'id' = p_patient_id;
  if v_matches <> 1 then
    raise exception 'Paciente não encontrado na fila ou identificador duplicado. Atualize o painel.' using errcode = 'P0002';
  end if;

  select q.value into v_patient
    from jsonb_array_elements(v_queue) q(value)
   where q.value->>'id' = p_patient_id
   limit 1;

  if v_patient->>'day' is distinct from v_day::text then
    raise exception 'Paciente fora da fila do dia atual' using errcode = '22023';
  end if;

  -- The command can only address a service registered on this patient.
  if not (
    coalesce(v_patient->'services', '[]'::jsonb) @> jsonb_build_array(p_service)
    or coalesce(v_patient->>'service','') = p_service
    or coalesce(v_patient->'serviceStates','{}'::jsonb) ? p_service
  ) then
    raise exception 'Este paciente não possui o serviço informado' using errcode = '42501';
  end if;

  v_states := case when jsonb_typeof(v_patient->'serviceStates') = 'object'
                   then v_patient->'serviceStates' else '{}'::jsonb end;
  v_state := v_states->p_service;
  v_status := coalesce(
    v_state->>'status',
    case
      when v_patient->>'status' = 'Atendido' then 'Liberado'
      when v_patient->>'status' = 'Chamado' and v_patient->>'calledService' = p_service then 'Chamado'
      else 'Aguardando'
    end
  );

  -- A retry with a new key also becomes a harmless no-op if the requested
  -- transition has already been applied by another device.
  if (p_action = 'call' and v_status = 'Chamado')
     or (p_action = 'attend' and v_status = 'Atendendo')
     or (p_action = 'cancel' and v_status = 'Aguardando')
     or (p_action = 'release' and v_status = 'Liberado') then
    v_updated := v_patient;
  else
    if (p_action = 'call' and v_status <> 'Aguardando')
       or (p_action = 'repeat' and v_status <> 'Chamado')
       or (p_action = 'attend' and v_status <> 'Chamado')
       or (p_action = 'cancel' and v_status <> 'Chamado')
       or (p_action = 'release' and v_status <> 'Atendendo') then
      raise exception 'O atendimento já mudou de estado. Atualize o painel para continuar.' using errcode = 'P0001';
    end if;

    v_label := coalesce(nullif(btrim(p_call_label), ''), p_service);
    if p_action in ('call','repeat') then
      v_state := jsonb_set(
        jsonb_set(coalesce(v_state, '{}'::jsonb), '{status}', '"Chamado"'::jsonb, true),
        '{updatedAt}', to_jsonb(v_now), true
      );
      v_state := jsonb_set(v_state, '{callLabel}', to_jsonb(v_label), true);
      v_states := jsonb_set(v_states, array[p_service], v_state, true);
      v_updated := jsonb_set(v_patient, '{serviceStates}', v_states, true);
      v_updated := jsonb_set(v_updated, '{activeService}', to_jsonb(p_service), true);
      v_updated := jsonb_set(v_updated, '{status}', '"Chamado"'::jsonb, true);
      v_updated := jsonb_set(v_updated, '{calledAt}', to_jsonb(v_now), true);
      v_updated := jsonb_set(v_updated, '{calledService}', to_jsonb(p_service), true);
      v_updated := jsonb_set(v_updated, '{calledLabel}', to_jsonb(v_label), true);
      v_updated := jsonb_set(v_updated, '{callDisplayMode}', '"room"'::jsonb, true);
    elsif p_action = 'attend' then
      v_state := jsonb_set(
        jsonb_set(coalesce(v_state, '{}'::jsonb), '{status}', '"Atendendo"'::jsonb, true),
        '{updatedAt}', to_jsonb(v_now), true
      );
      v_states := jsonb_set(v_states, array[p_service], v_state, true);
      v_updated := jsonb_set(v_patient, '{serviceStates}', v_states, true);
      v_updated := jsonb_set(v_updated, '{activeService}', to_jsonb(p_service), true);
      v_updated := jsonb_set(v_updated, '{status}', '"Chamado"'::jsonb, true);
      v_updated := jsonb_set(v_updated, '{calledService}', to_jsonb(p_service), true);
      v_updated := jsonb_set(v_updated, '{attendingAt}', to_jsonb(v_now), true);
    elsif p_action = 'cancel' then
      v_state := jsonb_set(
        jsonb_set(coalesce(v_state, '{}'::jsonb), '{status}', '"Aguardando"'::jsonb, true),
        '{updatedAt}', to_jsonb(v_now), true
      );
      v_states := jsonb_set(v_states, array[p_service], v_state, true);
      v_updated := jsonb_set(v_patient, '{serviceStates}', v_states, true);
      if v_updated->>'calledService' = p_service then
        v_updated := jsonb_set(v_updated, '{calledService}', '""'::jsonb, true);
        v_updated := jsonb_set(v_updated, '{calledLabel}', '""'::jsonb, true);
        v_updated := jsonb_set(v_updated, '{calledAt}', '0'::jsonb, true);
      end if;
      if v_updated->>'activeService' = p_service then
        v_updated := jsonb_set(v_updated, '{activeService}', '""'::jsonb, true);
      end if;
      select coalesce(bool_or(lower(coalesce(st.value->>'status','')) in ('chamado','atendendo')), false)
        into v_has_active
        from jsonb_each(v_states) st
       where st.key <> p_service;
      v_updated := jsonb_set(v_updated, '{status}', to_jsonb(case when v_has_active then 'Chamado' else 'Aguardando' end), true);
    elsif p_action = 'release' then
      v_state := jsonb_set(
        jsonb_set(coalesce(v_state, '{}'::jsonb), '{status}', '"Liberado"'::jsonb, true),
        '{updatedAt}', to_jsonb(v_now), true
      );
      v_states := jsonb_set(v_states, array[p_service], v_state, true);
      v_updated := jsonb_set(v_patient, '{serviceStates}', v_states, true);
      v_updated := jsonb_set(v_updated, '{activeService}', to_jsonb(p_service), true);
      v_updated := jsonb_set(v_updated, '{releasedAt}', to_jsonb(v_now), true);

      v_work_services := coalesce(v_patient->'services', '[]'::jsonb);
      if jsonb_typeof(v_work_services) <> 'array' or jsonb_array_length(v_work_services) = 0 then
        if coalesce(v_patient->>'room','') <> '' and coalesce(v_patient->>'room','') !~* '^Sala[[:space:]]*5([[:space:]]|$)' then
          v_work_services := jsonb_build_array(coalesce(v_patient->>'service', p_service));
        else
          v_work_services := jsonb_build_array(p_service);
        end if;
      end if;

      select count(*),
             count(*) filter (where lower(coalesce(v_states->s.value->>'status','')) = 'liberado'),
             coalesce(bool_or(lower(coalesce(v_states->s.value->>'status','')) in ('chamado','atendendo')), false)
        into v_total, v_released, v_has_active
        from jsonb_array_elements_text(v_work_services) with ordinality s(value, ordinality)
       where upper(btrim(s.value)) <> 'ATENDIMENTO MÉDICO'
         and not exists (
           select 1
             from jsonb_array_elements_text(coalesce(v_patient->'rooms','[]'::jsonb)) with ordinality r(value, ordinality)
            where r.ordinality = s.ordinality
              and r.value ~* '^Sala[[:space:]]*5([[:space:]]|$)'
         );
      if v_total > 0 and v_released = v_total then
        v_updated := jsonb_set(v_updated, '{status}', '"Atendido"'::jsonb, true);
        v_updated := jsonb_set(v_updated, '{attendedAt}', to_jsonb(v_now), true);
        v_updated := jsonb_set(v_updated, '{exitTime}', to_jsonb(to_char(clock_timestamp() at time zone 'America/Manaus','HH24:MI')), true);
      else
        v_updated := jsonb_set(v_updated, '{status}', to_jsonb(case when v_has_active then 'Chamado' else 'Aguardando' end), true);
      end if;
    end if;
    v_changed := v_updated is distinct from v_patient;
  end if;

  if v_changed then
    select coalesce(jsonb_agg(case when q.value->>'id' = p_patient_id then v_updated else q.value end order by q.ordinality), '[]'::jsonb)
      into v_new_queue
      from jsonb_array_elements(v_queue) with ordinality q(value, ordinality);

    update app_private.favmed_queue_days
       set queue = v_new_queue, updated_by = auth.uid(), updated_at = now()
     where service_day = v_day;

    insert into app_private.favmed_queue_state(singleton, queue, version)
    values (true, '[]'::jsonb, 0)
    on conflict (singleton) do nothing;
    select s.version into v_version
      from app_private.favmed_queue_state s
     where s.singleton = true
     for update;
    v_new_version := coalesce(v_version,0) + 1;
    update app_private.favmed_queue_state
       set version = v_new_version, updated_by = auth.uid(), updated_at = now()
     where singleton = true;
  else
    select s.version into v_new_version
      from app_private.favmed_queue_state s
     where s.singleton = true;
    v_new_version := coalesce(v_new_version,0);
  end if;

  v_updated := coalesce(v_updated, v_patient);
  v_saved_result := jsonb_build_object(
    'changed', v_changed,
    'patient', v_updated,
    'version', v_new_version,
    'operation_id', p_operation_id
  );
  update app_private.favmed_queue_operations
     set result = v_saved_result
   where operation_id = p_operation_id;

  return v_saved_result;
end;
$function$;

revoke all on function app_private.favmed_apply_queue_operation(uuid,text,text,text,text) from public, anon;
grant execute on function app_private.favmed_apply_queue_operation(uuid,text,text,text,text) to authenticated;
