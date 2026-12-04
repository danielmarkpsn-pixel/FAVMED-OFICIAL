-- Resolve legacy queue insurance names to Financeiro records when names match.
-- This keeps old attended queue items reportable after their insurer is registered.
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
      'insurance',e.insurance_name,'insuranceId',coalesce(e.insurance_id,matched_insurance.id),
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
    select i.id from public.favmed_insurances i
    where i.id=e.insurance_id or lower(btrim(i.name))=lower(btrim(e.insurance_name))
    order by (i.id=e.insurance_id) desc limit 1
  ) matched_insurance on true
  left join lateral (
    select pr.amount from public.favmed_insurance_exam_prices pr
    where pr.active=true and pr.insurance_id=coalesce(e.insurance_id,matched_insurance.id)
      and lower(btrim(pr.exam_name))=lower(btrim(e.exam_name))
    order by pr.updated_at desc limit 1
  ) price on true
  where e.service_day between p_from and p_to
    and (p_insurance_id is null or coalesce(e.insurance_id,matched_insurance.id)=p_insurance_id);
  return v_rows;
end;
$function$;
revoke all on function public.favmed_finance_exam_report_data(date,date,uuid) from public,anon;
grant execute on function public.favmed_finance_exam_report_data(date,date,uuid) to authenticated;