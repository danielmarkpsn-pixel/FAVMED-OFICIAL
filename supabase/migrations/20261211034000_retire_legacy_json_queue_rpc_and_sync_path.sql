-- Retire the legacy JSON queue API. Preserve favmed_queue_days and its
-- historical rows, but prevent application roles from using old RPCs.
-- The current frontend and public waiting-room endpoint use relational RPCs.

revoke execute on function public.favmed_get_queue() from public, anon, authenticated;
revoke execute on function public.favmed_get_queue_version() from public, anon, authenticated;
revoke execute on function public.favmed_set_queue(jsonb,bigint) from public, anon, authenticated;

revoke execute on function app_private.favmed_get_queue(boolean,text) from public, anon, authenticated;
revoke execute on function app_private.favmed_get_queue_version() from public, anon, authenticated;
revoke execute on function app_private.favmed_set_queue(jsonb,bigint) from public, anon, authenticated;

-- The legacy JSON->relational shadow trigger is no longer needed. Keep the
-- JSON table and all historical snapshots intact; only disable this trigger.
alter table app_private.favmed_queue_days
  disable trigger favmed_sync_relational_queue_from_json;
