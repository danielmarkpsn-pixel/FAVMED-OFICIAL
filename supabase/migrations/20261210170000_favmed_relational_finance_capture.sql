-- Relational-native finance event capture for the shadow queue.
-- Additive only: JSON queue remains authoritative until application cutover.
create or replace function app_private.capture_finance_events_from_relational_entry(p_entry_id uuid)
returns void
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
  v_entry app_private.favmed_queue_entries%rowtype;
  v_exam record;
  v_insurance_id uuid;
  v_insurance_name text;
  v_attendance text;
  v_completed_at timestamptz;
  v_unit numeric(12,2);
  v_patient_key text;
begin
  select * into v_entry from app_private.favmed_queue_entries where id=p_entry_id;
  if not found then return; end if;
  v_patient_key := coalesce(nullif(v_entry.source_patient_id,''),nullif(v_entry.cpf,''),nullif(v_entry.patient_name,''));
  if v_patient_key is null then return; end if;

  v_insurance_name := coalesce(nullif(btrim(v_entry.insurance),''),'Sem convênio');
  v_insurance_id := null;
  if coalesce(v_entry.insurance_id,'') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    v_insurance_id := v_entry.insurance_id::uuid;
  else
    select i.id into v_insurance_id from public.favmed_insurances i
    where lower(btrim(i.name))=lower(btrim(v_insurance_name))
    order by i.created_at limit 1;
  end if;

  select string_agg(t.exam_type, ', ' order by t.type_position)
  into v_attendance
  from app_private.favmed_queue_entry_types t where t.queue_entry_id=p_entry_id;

  v_completed_at := coalesce(to_timestamp(v_entry.attended_at_epoch_ms/1000.0),now());

  for v_exam in
    select ex.room_name,ex.exam_name,s.service_name
    from app_private.favmed_queue_entry_exams ex
    join app_private.favmed_queue_entry_services s
      on s.queue_entry_id=ex.queue_entry_id and s.room_name=ex.room_name
    where ex.queue_entry_id=p_entry_id
      and (lower(coalesce(s.status,''))='liberado'
        or (not s.state_present and v_entry.status='Atendido'))
    order by s.service_position,ex.exam_position
  loop
    select pr.amount into v_unit from public.favmed_insurance_exam_prices pr
    where pr.active=true and pr.insurance_id=v_insurance_id
      and lower(btrim(pr.exam_name))=lower(btrim(v_exam.exam_name))
    order by pr.updated_at desc limit 1;

    insert into public.favmed_finance_exam_events(
      source_key,service_day,patient_key,patient_name,patient_cpf,insurance_id,
      insurance_name,company_name,attendance_name,room_name,exam_name,
      quantity,unit_amount,total_amount,completed_at
    ) values(
      md5(concat_ws('|',v_entry.service_day::text,v_patient_key,v_exam.room_name,v_exam.exam_name)),
      v_entry.service_day,v_patient_key,coalesce(nullif(btrim(v_entry.patient_name),''),'Paciente'),
      nullif(btrim(v_entry.cpf),''),v_insurance_id,v_insurance_name,v_entry.company,
      coalesce(nullif(v_attendance,''),v_exam.service_name),v_exam.room_name,v_exam.exam_name,
      1,v_unit,v_unit,v_completed_at
    ) on conflict(source_key) do nothing;
  end loop;
end;
$$;

create or replace function app_private.capture_relational_finance_from_child()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $$
begin
  if tg_table_name='favmed_queue_entry_services' then
    perform app_private.capture_finance_events_from_relational_entry(new.queue_entry_id);
  elsif tg_table_name='favmed_queue_entry_exams' then
    perform app_private.capture_finance_events_from_relational_entry(new.queue_entry_id);
  elsif tg_table_name='favmed_queue_entry_types' then
    update public.favmed_finance_exam_events ev
       set attendance_name=(
         select string_agg(t.exam_type, ', ' order by t.type_position)
         from app_private.favmed_queue_entry_types t
         where t.queue_entry_id=new.queue_entry_id
       )
     where ev.patient_key=(
       select coalesce(nullif(e.source_patient_id,''),nullif(e.cpf,''),nullif(e.patient_name,''))
       from app_private.favmed_queue_entries e where e.id=new.queue_entry_id
     )
       and ev.service_day=(select e.service_day from app_private.favmed_queue_entries e where e.id=new.queue_entry_id);
  end if;
  return new;
end;
$$;

create or replace function app_private.capture_relational_finance_from_entry()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $$
begin
  perform app_private.capture_finance_events_from_relational_entry(new.id);
  return new;
end;
$$;

create or replace function app_private.remove_reversed_sala5_finance_events_from_relational_entry()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
  v_patient_key text;
begin
  if old.aso_completed is distinct from true or new.aso_completed is distinct from false then
    return new;
  end if;
  v_patient_key := coalesce(nullif(new.source_patient_id,''),nullif(new.cpf,''),nullif(new.patient_name,''));
  if v_patient_key is null then return new; end if;

  delete from public.favmed_finance_exam_events ev
  using app_private.favmed_queue_entry_exams ex
  where ex.queue_entry_id=new.id
    and ex.room_name ~* '^Sala[[:space:]]*5([[:space:]]|$)'
    and ev.source_key=md5(concat_ws('|',new.service_day::text,v_patient_key,ex.room_name,ex.exam_name));
  return new;
end;
$$;

drop trigger if exists favmed_relational_finance_service_capture on app_private.favmed_queue_entry_services;
create trigger favmed_relational_finance_service_capture
after insert or update of status on app_private.favmed_queue_entry_services
for each row execute function app_private.capture_relational_finance_from_child();

drop trigger if exists favmed_relational_finance_exam_capture on app_private.favmed_queue_entry_exams;
create trigger favmed_relational_finance_exam_capture
after insert on app_private.favmed_queue_entry_exams
for each row execute function app_private.capture_relational_finance_from_child();

drop trigger if exists favmed_relational_finance_type_refresh on app_private.favmed_queue_entry_types;
create trigger favmed_relational_finance_type_refresh
after insert on app_private.favmed_queue_entry_types
for each row execute function app_private.capture_relational_finance_from_child();

drop trigger if exists favmed_relational_finance_entry_capture on app_private.favmed_queue_entries;
create trigger favmed_relational_finance_entry_capture
after insert or update of status on app_private.favmed_queue_entries
for each row execute function app_private.capture_relational_finance_from_entry();

drop trigger if exists favmed_relational_sala5_finance_reversal on app_private.favmed_queue_entries;
create trigger favmed_relational_sala5_finance_reversal
after update of aso_completed on app_private.favmed_queue_entries
for each row execute function app_private.remove_reversed_sala5_finance_events_from_relational_entry();

revoke all on function app_private.capture_finance_events_from_relational_entry(uuid) from public, anon, authenticated;
revoke all on function app_private.capture_relational_finance_from_child() from public, anon, authenticated;
revoke all on function app_private.capture_relational_finance_from_entry() from public, anon, authenticated;
revoke all on function app_private.remove_reversed_sala5_finance_events_from_relational_entry() from public, anon, authenticated;
