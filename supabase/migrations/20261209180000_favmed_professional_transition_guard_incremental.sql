-- Validate only patients changed in the queue update.
-- The previous trigger repeatedly searched the full new queue for every old
-- patient (quadratic work) even when a single service state changed.
CREATE OR REPLACE FUNCTION app_private.favmed_validate_professional_queue_transitions()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog'
AS $function$
DECLARE
  v_role text;
  v_old_patient jsonb;
  v_new_patient jsonb;
  v_old_states jsonb;
  v_new_states jsonb;
  v_service text;
  v_old_status text;
  v_new_status text;
BEGIN
  SELECT p.role
    INTO v_role
    FROM public.profiles p
   WHERE p.id = auth.uid()
     AND p.active = true;

  IF coalesce(v_role, '') <> 'profissional' THEN
    RETURN NEW;
  END IF;

  IF EXISTS (
    SELECT 1
      FROM jsonb_array_elements(coalesce(OLD.queue, '[]'::jsonb)) AS old_rows(value)
      LEFT JOIN jsonb_array_elements(coalesce(NEW.queue, '[]'::jsonb)) AS new_rows(value)
        ON new_rows.value->>'id' = old_rows.value->>'id'
     WHERE new_rows.value IS NULL
  ) THEN
    RAISE EXCEPTION 'Profissional não pode remover pacientes da fila'
      USING errcode = '42501';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM jsonb_array_elements(coalesce(NEW.queue, '[]'::jsonb)) AS new_rows(value)
      LEFT JOIN jsonb_array_elements(coalesce(OLD.queue, '[]'::jsonb)) AS old_rows(value)
        ON old_rows.value->>'id' = new_rows.value->>'id'
     WHERE old_rows.value IS NULL
  ) THEN
    RAISE EXCEPTION 'Profissional não pode cadastrar pacientes na fila'
      USING errcode = '42501';
  END IF;

  FOR v_old_patient, v_new_patient IN
    SELECT old_rows.value, new_rows.value
      FROM jsonb_array_elements(coalesce(OLD.queue, '[]'::jsonb)) AS old_rows(value)
      JOIN jsonb_array_elements(coalesce(NEW.queue, '[]'::jsonb)) AS new_rows(value)
        ON new_rows.value->>'id' = old_rows.value->>'id'
     WHERE old_rows.value IS DISTINCT FROM new_rows.value
  LOOP
    v_old_states := CASE
      WHEN jsonb_typeof(v_old_patient->'serviceStates') = 'object'
      THEN v_old_patient->'serviceStates'
      ELSE '{}'::jsonb
    END;

    v_new_states := CASE
      WHEN jsonb_typeof(v_new_patient->'serviceStates') = 'object'
      THEN v_new_patient->'serviceStates'
      ELSE '{}'::jsonb
    END;

    FOR v_service IN
      SELECT k FROM jsonb_object_keys(v_old_states) AS old_keys(k)
      UNION
      SELECT k FROM jsonb_object_keys(v_new_states) AS new_keys(k)
    LOOP
      v_old_status := coalesce(
        v_old_states->v_service->>'status',
        CASE
          WHEN v_old_patient->>'status' = 'Atendido' THEN 'Liberado'
          WHEN v_old_patient->>'status' = 'Chamado'
               AND v_old_patient->>'calledService' = v_service THEN 'Chamado'
          ELSE 'Aguardando'
        END
      );

      v_new_status := coalesce(
        v_new_states->v_service->>'status',
        CASE
          WHEN v_new_patient->>'status' = 'Atendido' THEN 'Liberado'
          WHEN v_new_patient->>'status' = 'Chamado'
               AND v_new_patient->>'calledService' = v_service THEN 'Chamado'
          ELSE 'Aguardando'
        END
      );

      IF v_old_status = v_new_status THEN
        CONTINUE;
      END IF;

      IF NOT (
        (v_old_status = 'Aguardando' AND v_new_status = 'Chamado')
        OR (v_old_status = 'Chamado' AND v_new_status IN ('Atendendo', 'Aguardando'))
        OR (v_old_status = 'Atendendo' AND v_new_status = 'Liberado')
      ) THEN
        RAISE EXCEPTION 'Transição inválida do atendimento: % -> % (serviço %)',
          v_old_status, v_new_status, v_service
          USING errcode = '42501';
      END IF;
    END LOOP;
  END LOOP;

  RETURN NEW;
END;
$function$;
