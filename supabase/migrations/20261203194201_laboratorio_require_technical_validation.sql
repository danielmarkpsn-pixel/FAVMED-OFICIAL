drop policy if exists lab_operator_update_results on public.lab_results;
create policy lab_operator_update_results on public.lab_results for update to authenticated
using (
 (select private.current_active_role()) = any (array['master','administrador']::text[])
 or ((select private.current_active_role()) = 'laboratorio' and (status in ('draft','entered') or (select private.lab_is_technical_responsible())))
)
with check (
 ((select private.current_active_role()) = 'laboratorio' and status in ('draft','entered'))
 or ((select private.lab_is_technical_responsible()) and status in ('validated','released','amended'))
 or ((select private.current_active_role()) = any (array['master','administrador']::text[]) and status in ('draft','entered'))
);