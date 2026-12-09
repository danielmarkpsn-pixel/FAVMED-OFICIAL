-- Capture financial events only for patients whose queue JSON changed.
-- Avoid the previous full-queue anti-join for every update.
CREATE OR REPLACE FUNCTION app_private.capture_finance_exam_events_from_queue_days()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog'
AS $function$
DECLARE
  v_changed_patients jsonb;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_changed_patients := coalesce(NEW.queue, '[]'::jsonb);
  ELSE
    SELECT coalesce(jsonb_agg(current_row.value), '[]'::jsonb)
      INTO v_changed_patients
      FROM jsonb_array_elements(coalesce(NEW.queue, '[]'::jsonb)) AS current_row(value)
      LEFT JOIN jsonb_array_elements(coalesce(OLD.queue, '[]'::jsonb)) AS previous_row(value)
        ON previous_row.value->>'id' = current_row.value->>'id'
     WHERE previous_row.value IS DISTINCT FROM current_row.value;
  END IF;

  PERFORM app_private.capture_finance_events_from_queue(NEW.service_day, v_changed_patients);
  RETURN NEW;
END;
$function$;
