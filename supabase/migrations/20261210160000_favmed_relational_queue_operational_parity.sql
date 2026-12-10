-- Additive operational parity fields for the relational shadow queue.
-- JSON remains authoritative; no frontend or RPC cutover in this migration.
alter table app_private.favmed_queue_entries
  add column if not exists active_service text,
  add column if not exists called_service text,
  add column if not exists called_label text,
  add column if not exists call_display_mode text;

update app_private.favmed_queue_entries e
set active_service = nullif(e.original_payload->>'activeService',''),
    called_service = nullif(e.original_payload->>'calledService',''),
    called_label = nullif(e.original_payload->>'calledLabel',''),
    call_display_mode = nullif(e.original_payload->>'callDisplayMode','')
where e.active_service is null
   or e.called_service is null
   or e.called_label is null
   or e.call_display_mode is null;

create table if not exists app_private.favmed_queue_relational_operations (
  operation_id uuid primary key,
  actor_id uuid not null,
  request jsonb not null,
  result jsonb,
  created_at timestamptz not null default now()
);
alter table app_private.favmed_queue_relational_operations enable row level security;
drop policy if exists favmed_queue_relational_operations_deny_direct_access
  on app_private.favmed_queue_relational_operations;
create policy favmed_queue_relational_operations_deny_direct_access
  on app_private.favmed_queue_relational_operations
  for all to public using (false) with check (false);
revoke all on app_private.favmed_queue_relational_operations from public, anon, authenticated;

comment on column app_private.favmed_queue_entries.active_service is
  'Shadow copy of JSON activeService; maintained for relational operational parity.';
comment on column app_private.favmed_queue_entries.called_service is
  'Shadow copy of JSON calledService; maintained for waiting-room parity.';
comment on column app_private.favmed_queue_entries.called_label is
  'Shadow copy of JSON calledLabel; maintained for waiting-room display.';
comment on column app_private.favmed_queue_entries.call_display_mode is
  'Shadow copy of JSON callDisplayMode; maintained for waiting-room display.';
