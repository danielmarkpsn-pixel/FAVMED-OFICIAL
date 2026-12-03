ALTER TABLE public.profiles
  DROP CONSTRAINT IF EXISTS profiles_role_check;
ALTER TABLE public.profiles
  ADD CONSTRAINT profiles_role_check
  CHECK (role = ANY (ARRAY['master','administrador','recepcao','profissional','sala','laboratorio']::text[]));

CREATE TABLE IF NOT EXISTS public.favmed_patient_directory (
  source_queue_id text PRIMARY KEY,
  cpf text,
  full_name text NOT NULL,
  birth_date text,
  insurance text,
  job_title text,
  registered_on date NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS favmed_patient_directory_cpf_idx
  ON public.favmed_patient_directory (cpf);
CREATE INDEX IF NOT EXISTS favmed_patient_directory_name_idx
  ON public.favmed_patient_directory (lower(full_name));

ALTER TABLE public.favmed_patient_directory ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.favmed_patient_directory FROM anon, public;
GRANT SELECT ON public.favmed_patient_directory TO authenticated;

DROP POLICY IF EXISTS favmed_patient_directory_lab_read ON public.favmed_patient_directory;
CREATE POLICY favmed_patient_directory_lab_read
  ON public.favmed_patient_directory
  FOR SELECT TO authenticated
  USING ((SELECT private.current_active_role()) = ANY (ARRAY['master','administrador','laboratorio']::text[]));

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
    SELECT value FROM jsonb_array_elements(coalesce(NEW.queue, '[]'::jsonb))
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

REVOKE ALL ON FUNCTION app_private.sync_laboratorio_patient_directory() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS favmed_sync_laboratorio_patient_directory ON app_private.favmed_queue_days;
CREATE TRIGGER favmed_sync_laboratorio_patient_directory
  AFTER INSERT OR UPDATE OF queue ON app_private.favmed_queue_days
  FOR EACH ROW EXECUTE FUNCTION app_private.sync_laboratorio_patient_directory();

INSERT INTO public.favmed_patient_directory
  (source_queue_id, cpf, full_name, birth_date, insurance, job_title, registered_on)
SELECT
  p.value->>'id',
  CASE WHEN length(regexp_replace(coalesce(p.value->>'cpf',''), '[^0-9]', '', 'g')) = 11
    THEN regexp_replace(p.value->>'cpf', '[^0-9]', '', 'g') ELSE NULL END,
  btrim(p.value->>'name'),
  nullif(p.value->>'birthDate',''),
  nullif(p.value->>'insurance',''),
  nullif(p.value->>'job',''),
  q.service_day
FROM app_private.favmed_queue_days q
CROSS JOIN LATERAL jsonb_array_elements(q.queue) p(value)
WHERE nullif(btrim(p.value->>'id'),'') IS NOT NULL
  AND nullif(btrim(p.value->>'name'),'') IS NOT NULL
ON CONFLICT (source_queue_id) DO UPDATE
SET cpf = EXCLUDED.cpf,
    full_name = EXCLUDED.full_name,
    birth_date = EXCLUDED.birth_date,
    insurance = EXCLUDED.insurance,
    job_title = EXCLUDED.job_title,
    registered_on = EXCLUDED.registered_on,
    updated_at = now();