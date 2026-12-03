drop policy if exists lab_operator_update_results on public.lab_results;
create policy lab_operator_update_results on public.lab_results for update to authenticated
using ((select private.current_active_role()) = any (array['master','administrador','laboratorio']::text[]))
with check (
 ((select private.current_active_role()) = any (array['master','administrador']::text[]))
 or (status in ('draft','entered') and (select private.current_active_role()) = 'laboratorio')
 or (status in ('validated','released','amended') and (select private.lab_is_technical_responsible()))
);