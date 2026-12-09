-- Reduce work performed while the single shared queue row is locked.
-- The patient directory only needs rows that actually changed in this queue write.
CREATE OR REPLACE FUNCTION app_private.sync_laboratorio_patient_directory()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
DECLARE
  v_patient jsonb;
  v_source_id text;
  v_name text;
  v_cpf text;
BEGIN
  FOR v_patient IN
    SELECT current_row.value
      FROM jsonb_array_elements(coalesce(NEW.queue, '[]'::jsonb)) AS current_row(value)
      LEFT JOIN jsonb_array_elements(
        CASE
          WHEN TG_OP = 'INSERT' THEN '[]'::jsonb
          ELSE coalesce(OLD.queue, '[]'::jsonb)
        END
      ) AS previous_row(value)
        ON previous_row.value->>'id' = current_row.value->>'id'
     WHERE previous_row.value IS DISTINCT FROM current_row.value
  LOOP
    v_source_id := nullif(btrim(v_patient->>'id'), '');
    v_name := nullif(btrim(v_patient->>'name'), '');
    IF v_source_id IS NULL OR v_name IS NULL THEN
      CONTINUE;
    END IF;

    v_cpf := nullif(regexp_replace(coalesce(v_patient->>'cpf', ''), '[^0-9]', '', 'g'), '');
    IF v_cpf IS NOT NULL AND length(v_cpf) <> 11 THEN
      v_cpf := NULL;
    END IF;

    INSERT INTO public.favmed_patient_directory
      (source_queue_id, cpf, full_name, birth_date, insurance, job_title, registered_on, updated_at)
    VALUES
      (v_source_id, v_cpf, v_name, nullif(v_patient->>'birthDate', ''),
       nullif(v_patient->>'insurance', ''), nullif(v_patient->>'job', ''),
       NEW.service_day, now())
    ON CONFLICT (source_queue_id) DO UPDATE
      SET cpf = EXCLUDED.cpf,
          full_name = EXCLUDED.full_name,
          birth_date = EXCLUDED.birth_date,
          insurance = EXCLUDED.insurance,
          job_title = EXCLUDED.job_title,
          registered_on = EXCLUDED.registered_on,
          updated_at = now();
  END LOOP;
  RETURN NEW;
END;
$function$;

-- Only inspect patients whose Sala 5 ASO was changed from completed to pending.
-- This avoids a nested full-queue scan on every unrelated queue update.
CREATE OR REPLACE FUNCTION app_private.remove_reversed_sala5_finance_events_from_queue_days()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
DECLARE
  v_new_patient jsonb;
  v_patient_key text;
  v_room_key text;
  v_exams jsonb;
  v_exam text;
BEGIN
  IF TG_OP <> 'UPDATE' THEN
    RETURN NEW;
  END IF;

  FOR v_new_patient IN
    SELECT current_row.value
      FROM jsonb_array_elements(coalesce(NEW.queue, '[]'::jsonb)) AS current_row(value)
      JOIN jsonb_array_elements(coalesce(OLD.queue, '[]'::jsonb)) AS previous_row(value)
        ON previous_row.value->>'id' = current_row.value->>'id'
     WHERE lower(coalesce(previous_row.value->>'asoCompleted', 'false')) = 'true'
       AND lower(coalesce(current_row.value->>'asoCompleted', 'false')) = 'false'
  LOOP
    v_patient_key := coalesce(
      nullif(v_new_patient->>'id', ''),
      nullif(v_new_patient->>'cpf', ''),
      nullif(v_new_patient->>'name', '')
    );
    IF v_patient_key IS NULL THEN
      CONTINUE;
    END IF;

    FOR v_room_key, v_exams IN
      SELECT e.key, e.value
        FROM jsonb_each(coalesce(v_new_patient->'examsByRoom', '{}'::jsonb)) AS e
       WHERE e.key ~* '^Sala[[:space:]]*5([[:space:]]|$)'
    LOOP
      FOR v_exam IN
        SELECT value FROM jsonb_array_elements_text(coalesce(v_exams, '[]'::jsonb))
      LOOP
        DELETE FROM public.favmed_finance_exam_events
         WHERE source_key = md5(concat_ws('|', NEW.service_day::text, v_patient_key, v_room_key, v_exam));
      END LOOP;
    END LOOP;
  END LOOP;

  RETURN NEW;
END;
$function$;
