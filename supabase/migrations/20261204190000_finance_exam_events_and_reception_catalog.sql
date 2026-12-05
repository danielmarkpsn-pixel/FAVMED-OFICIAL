-- Durable Financeiro history for examinations released from the Reception queue.
-- The Financeiro catalog remains the source of truth; Reception reads it read-only.

create table if not exists public.favmed_finance_exam_events (
  id uuid primary key default gen_random_uuid(),
  source_key text not null unique,
  service_day date not null,
  patient_key text not null,
  patient_name text not null,
  patient_cpf text,
  insurance_id uuid,
  insurance_name text not null,
  company_name text,
  attendance_name text,
  room_name text not null,
  exam_name text not null,
  quantity integer not null default 1 check (quantity > 0),
  unit_amount numeric(12,2),
  total_amount numeric(12,2),
  completed_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create index if not exists favmed_finance_exam_events_day_insurance_idx
  on public.favmed_finance_exam_events(service_day, insurance_id);
create index if not exists favmed_finance_exam_events_patient_idx
  on public.favmed_finance_exam_events(patient_key, service_day);
alter table public.favmed_finance_exam_events enable row level security;
grant select on public.favmed_finance_exam_events to authenticated;
drop policy if exists favmed_finance_exam_events_read_admin on public.favmed_finance_exam_events;
create policy favmed_finance_exam_events_read_admin
  on public.favmed_finance_exam_events for select to authenticated
  using (private.current_active_role() in ('master','administrador'));

create or replace function app_private.capture_finance_events_from_queue(p_day date, p_queue jsonb)
returns void language plpgsql security definer set search_path = pg_catalog
as $function$
declare
  v_patient jsonb; v_room_key text; v_exams jsonb; v_exam text;
  v_service text; v_state jsonb; v_insurance_id uuid; v_insurance_name text;
  v_company text; v_attendance text; v_patient_key text;
  v_completed_at timestamptz; v_unit numeric(12,2); v_has_states boolean;
begin
  if p_day is null or jsonb_typeof(coalesce(p_queue,'[]'::jsonb)) <> 'array' then return; end if;
  for v_patient in select value from jsonb_array_elements(coalesce(p_queue,'[]'::jsonb))
  loop
    v_patient_key := coalesce(nullif(v_patient->>'id',''),nullif(v_patient->>'cpf',''),nullif(v_patient->>'name',''));
    if v_patient_key is null then continue; end if;
    v_insurance_name := coalesce(nullif(btrim(v_patient->>'insurance'),''),'Sem convênio');
    v_insurance_id := null;
    if coalesce(v_patient->>'insuranceId','') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      v_insurance_id := (v_patient->>'insuranceId')::uuid;
    else
      select i.id into v_insurance_id from public.favmed_insurances i
      where lower(btrim(i.name))=lower(btrim(v_insurance_name))
      order by i.created_at limit 1;
    end if;
    v_company := coalesce(nullif(btrim(v_patient->>'companyName'),''),nullif(btrim(v_patient->>'company_name'),''),nullif(btrim(v_patient->>'company'),''),nullif(btrim(v_patient->>'empresa'),''));
    select string_agg(x.value,', ' order by x.ordinality) into v_attendance
    from jsonb_array_elements_text(coalesce(v_patient->'examTypes','[]'::jsonb)) with ordinality x(value,ordinality);
    v_completed_at := now();
    if coalesce(v_patient->>'attendedAt','') ~ '^[0-9]+([.][0-9]+)?$' then
      v_completed_at := to_timestamp((v_patient->>'attendedAt')::numeric/1000.0);
    end if;
    v_has_states := jsonb_typeof(v_patient->'serviceStates')='object'
      and (select count(*) from jsonb_object_keys(coalesce(v_patient->'serviceStates','{}'::jsonb)))>0;

    if jsonb_typeof(v_patient->'examsByRoom')='object' then
      for v_room_key,v_exams in select e.key,e.value from jsonb_each(v_patient->'examsByRoom') e
      loop
        select svc.value into v_service
        from jsonb_array_elements_text(coalesce(v_patient->'rooms','[]'::jsonb)) with ordinality rm(value,ordinality)
        left join jsonb_array_elements_text(coalesce(v_patient->'services','[]'::jsonb)) with ordinality svc(value,ordinality) using (ordinality)
        where rm.value=v_room_key limit 1;
        v_service := coalesce(v_service,nullif(v_patient->>'service',''),v_room_key);
        v_state := coalesce(v_patient->'serviceStates','{}'::jsonb)->v_service;
        if coalesce(v_state->>'status','')<>'Liberado'
          and not (coalesce(v_patient->>'status','')='Atendido' and not v_has_states) then continue; end if;
        for v_exam in select value from jsonb_array_elements_text(coalesce(v_exams,'[]'::jsonb))
        loop
          select pr.amount into v_unit from public.favmed_insurance_exam_prices pr
          where pr.active=true and pr.insurance_id=v_insurance_id
            and lower(btrim(pr.exam_name))=lower(btrim(v_exam))
          order by pr.updated_at desc limit 1;
          insert into public.favmed_finance_exam_events(
            source_key,service_day,patient_key,patient_name,patient_cpf,insurance_id,insurance_name,
            company_name,attendance_name,room_name,exam_name,quantity,unit_amount,total_amount,completed_at
          ) values (
            md5(concat_ws('|',p_day::text,v_patient_key,v_room_key,v_exam)),p_day,v_patient_key,
            coalesce(nullif(btrim(v_patient->>'name'),''),'Paciente'),nullif(btrim(v_patient->>'cpf'),''),
            v_insurance_id,v_insurance_name,v_company,coalesce(nullif(v_attendance,''),v_service),
            v_room_key,v_exam,1,v_unit,v_unit,v_completed_at
          ) on conflict (source_key) do nothing;
        end loop;
      end loop;
    elsif coalesce(v_patient->>'status','')='Atendido' and jsonb_typeof(v_patient->'examNames')='array' then
      for v_exam in select value from jsonb_array_elements_text(v_patient->'examNames')
      loop
        select pr.amount into v_unit from public.favmed_insurance_exam_prices pr
        where pr.active=true and pr.insurance_id=v_insurance_id
          and lower(btrim(pr.exam_name))=lower(btrim(v_exam))
        order by pr.updated_at desc limit 1;
        insert into public.favmed_finance_exam_events(
          source_key,service_day,patient_key,patient_name,patient_cpf,insurance_id,insurance_name,
          company_name,attendance_name,room_name,exam_name,quantity,unit_amount,total_amount,completed_at
        ) values (
          md5(concat_ws('|',p_day::text,v_patient_key,coalesce(v_patient->>'room','Sala não definida'),v_exam)),
          p_day,v_patient_key,coalesce(nullif(btrim(v_patient->>'name'),''),'Paciente'),
          nullif(btrim(v_patient->>'cpf'),''),v_insurance_id,v_insurance_name,v_company,
          coalesce(nullif(v_attendance,''),nullif(v_patient->>'service','')),
          coalesce(nullif(v_patient->>'room',''),'Sala não definida'),v_exam,1,v_unit,v_unit,v_completed_at
        ) on conflict (source_key) do nothing;
      end loop;
    end if;
  end loop;
end;
$function$;

create or replace function app_private.capture_finance_exam_events_from_queue_days()
returns trigger language plpgsql security definer set search_path = pg_catalog
as $function$
begin
  perform app_private.capture_finance_events_from_queue(new.service_day,new.queue);
  return new;
end;
$function$;
drop trigger if exists favmed_capture_finance_exam_events on app_private.favmed_queue_days;
create trigger favmed_capture_finance_exam_events
before insert or update of queue on app_private.favmed_queue_days
for each row execute function app_private.capture_finance_exam_events_from_queue_days();

-- Preserve a durable copy of completed items already present in the queue history.
select app_private.capture_finance_events_from_queue(q.service_day,q.queue)
from app_private.favmed_queue_days q;

create or replace function public.favmed_finance_exam_report_data(p_from date,p_to date,p_insurance_id uuid default null)
returns jsonb language plpgsql security definer
set search_path = pg_catalog,public,private
as $function$
declare v_role text; v_rows jsonb;
begin
  if p_from is null or p_to is null or p_from>p_to or p_to-p_from>730 then
    raise exception 'Período inválido. Informe até 731 dias.' using errcode='22023';
  end if;
  v_role:=private.current_active_role();
  if v_role not in ('master','administrador') then
    raise exception 'Acesso não autorizado ao relatório financeiro.' using errcode='42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'service_day',e.service_day,
    'patient',jsonb_build_object(
      'id',e.patient_key,'name',e.patient_name,'cpf',e.patient_cpf,
      'insurance',e.insurance_name,'insuranceId',e.insurance_id,
      'companyName',e.company_name,'service',e.attendance_name,'room',e.room_name,
      'status','Atendido','examNames',jsonb_build_array(e.exam_name),
      'examPriceSnapshot',jsonb_build_array(jsonb_build_object(
        'exam_name',e.exam_name,'quantity',e.quantity,'unit_amount',coalesce(e.unit_amount,price.amount)
      ))
    )
  ) order by e.service_day,e.patient_name,e.exam_name),'[]'::jsonb)
  into v_rows
  from public.favmed_finance_exam_events e
  left join lateral (
    select pr.amount from public.favmed_insurance_exam_prices pr
    where pr.active=true and pr.insurance_id=e.insurance_id
      and lower(btrim(pr.exam_name))=lower(btrim(e.exam_name))
    order by pr.updated_at desc limit 1
  ) price on true
  where e.service_day between p_from and p_to
    and (p_insurance_id is null or e.insurance_id=p_insurance_id);
  return v_rows;
end;
$function$;
revoke all on function public.favmed_finance_exam_report_data(date,date,uuid) from public,anon;
grant execute on function public.favmed_finance_exam_report_data(date,date,uuid) to authenticated;
revoke all on function app_private.capture_finance_events_from_queue(date,jsonb) from public,anon,authenticated;
revoke all on function app_private.capture_finance_exam_events_from_queue_days() from public,anon,authenticated;

-- Automatic queue cleanup is deliberately disabled; only manual UI actions may delete queue rows.
create or replace function app_private.favmed_daily_cleanup()
returns jsonb language plpgsql security definer set search_path = pg_catalog
as $function$
begin
  return jsonb_build_object('automatic_cleanup_enabled',false,'expired_days_removed',0,
    'message','Limpeza automática desativada. Use somente as opções manuais da Recepção.','checked_at',now());
end;
$function$;
