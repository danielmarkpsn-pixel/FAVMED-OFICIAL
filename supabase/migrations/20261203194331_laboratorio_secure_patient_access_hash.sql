create or replace function public.lab_public_result_lookup(p_access_code text, p_cpf text)
returns table (order_number bigint, patient_name text, exam_name text, result_text text, result_numeric numeric, result_unit text, reference_text text, abnormal_flag text, released_at timestamptz)
language sql stable security definer set search_path = pg_catalog, public, extensions as $$
 select o.order_number,d.full_name,e.name,r.result_text,r.result_numeric,r.result_unit,r.reference_text,r.abnormal_flag,r.released_at
 from public.lab_result_access a
 join public.lab_orders o on o.id=a.order_id
 join public.favmed_patient_directory d on d.source_queue_id=o.patient_source_id
 join public.lab_order_items i on i.order_id=o.id
 join public.lab_exams e on e.id=i.exam_id
 join public.lab_results r on r.order_item_id=i.id
 where a.access_code_hash=encode(extensions.digest(lower(btrim(coalesce(p_access_code,''))),'sha256'),'hex')
 and a.cpf_hash=encode(extensions.digest(regexp_replace(coalesce(p_cpf,''),'[^0-9]','','g') || ':' || lower(btrim(coalesce(p_access_code,''))),'sha256'),'hex')
 and length(regexp_replace(coalesce(p_cpf,''),'[^0-9]','','g'))=11
 and a.revoked_at is null and (a.expires_at is null or a.expires_at>now())
 and r.status='released' and i.status='released' and o.status='released'
 order by e.name;
$$;
revoke all on function public.lab_public_result_lookup(text,text) from public;
grant execute on function public.lab_public_result_lookup(text,text) to anon, authenticated;