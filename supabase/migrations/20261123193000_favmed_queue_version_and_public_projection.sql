-- Reduce staff polling cost and move public queue projection work to writes.
-- This migration is intentionally committed to the feature branch only; it is not
-- applied to the production database by this change.

create table if not exists app_private.favmed_public_queue_days (
  service_day date primary key,
  queue jsonb not null default '[]'::jsonb,
  updated_at timestamptz not null default now(),
  constraint favmed_public_queue_days_queue_is_array
    check (jsonb_typeof(queue) = 'array')
);

alter table app_private.favmed_public_queue_days enable row level security;

drop policy if exists favmed_public_queue_days_deny_direct_access
  on app_private.favmed_public_queue_days;

create policy favmed_public_queue_days_deny_direct_access
  on app_private.favmed_public_queue_days
  for all to public
  using (false)
  with check (false);

revoke all on table app_private.favmed_public_queue_days from public, anon, authenticated;

create or replace function app_private.favmed_build_public_queue(p_day date, p_queue jsonb)
returns jsonb
language sql
stable
set search_path to 'pg_catalog'
as $function$
  select coalesce(jsonb_agg(
    jsonb_build_object(
      'id', p.value->'id',
      'name', coalesce(nullif(btrim(p.value->>'name'), ''), 'Paciente'),
      'room', p.value->'room',
      'rooms', p.value->'rooms',
      'services', p.value->'services',
      'service', p.value->'service',
      'serviceStates', (
        select coalesce(jsonb_object_agg(st.key, jsonb_build_object(
          'status', st.value->'status',
          'updatedAt', st.value->'updatedAt',
          'callLabel', st.value->'callLabel'
        )), '{}'::jsonb)
        from jsonb_each(
          case
            when jsonb_typeof(p.value->'serviceStates') = 'object'
              then p.value->'serviceStates'
            else '{}'::jsonb
          end
        ) st
      ),
      'status', p.value->'status',
      'priority', p.value->'priority',
      'created', p.value->'created',
      'time', p.value->'time',
      'day', p.value->'day',
      'receptionCall', case
        when jsonb_typeof(p.value->'receptionCall') = 'object' then jsonb_build_object(
          'status', p.value->'receptionCall'->'status',
          'service', p.value->'receptionCall'->'service',
          'callLabel', p.value->'receptionCall'->'callLabel',
          'updatedAt', p.value->'receptionCall'->'updatedAt'
        )
        else null
      end
    ) order by p.ordinality
  ), '[]'::jsonb)
  from jsonb_array_elements(coalesce(p_queue, '[]'::jsonb)) with ordinality as p(value, ordinality)
  where p.value->>'day' = p_day::text;
$function$;

revoke all on function app_private.favmed_build_public_queue(date, jsonb) from public, anon, authenticated;

create or replace function app_private.favmed_refresh_public_queue_projection()
returns trigger
language plpgsql
security definer
set search_path to 'pg_catalog'
as $function$
declare
  v_day date;
  v_projection jsonb;
begin
  if tg_op = 'DELETE' then
    delete from app_private.favmed_public_queue_days
    where service_day = old.service_day;
    return null;
  end if;

  v_day := new.service_day;

  v_projection := app_private.favmed_build_public_queue(
    v_day,
    coalesce(new.queue, '[]'::jsonb)
  );

  if tg_op = 'UPDATE'
     and old.service_day is distinct from new.service_day then
    delete from app_private.favmed_public_queue_days
    where service_day = old.service_day;
  end if;

  insert into app_private.favmed_public_queue_days(service_day, queue, updated_at)
  values (v_day, v_projection, now())
  on conflict (service_day) do update
    set queue = excluded.queue,
        updated_at = excluded.updated_at;

  return null;
end;
$function$;

revoke all on function app_private.favmed_refresh_public_queue_projection() from public, anon, authenticated;

-- Keep the projection empty if a privileged maintenance operation truncates
-- the source table. Normal daily cleanup uses DELETE and is handled above.
create or replace function app_private.favmed_clear_public_queue_projection()
returns trigger
language plpgsql
security definer
set search_path to 'pg_catalog'
as $function$
begin
  delete from app_private.favmed_public_queue_days;
  return null;
end;
$function$;

revoke all on function app_private.favmed_clear_public_queue_projection() from public, anon, authenticated;

drop trigger if exists favmed_refresh_public_queue_projection
  on app_private.favmed_queue_days;

create trigger favmed_refresh_public_queue_projection
after insert or update or delete on app_private.favmed_queue_days
for each row execute function app_private.favmed_refresh_public_queue_projection();

drop trigger if exists favmed_clear_public_queue_projection
  on app_private.favmed_queue_days;

create trigger favmed_clear_public_queue_projection
after truncate on app_private.favmed_queue_days
for each statement execute function app_private.favmed_clear_public_queue_projection();

-- Backfill the projection once for any queue day that already exists.
insert into app_private.favmed_public_queue_days(service_day, queue, updated_at)
select q.service_day,
       app_private.favmed_build_public_queue(q.service_day, q.queue),
       coalesce(q.updated_at, now())
from app_private.favmed_queue_days q
on conflict (service_day) do update
  set queue = excluded.queue,
      updated_at = excluded.updated_at;

create or replace function app_private.favmed_get_queue_version()
returns bigint
language plpgsql
stable
security definer
set search_path to 'pg_catalog'
as $function$
declare
  v_role text;
  v_version bigint;
begin
  select p.role into v_role
  from public.profiles p
  where p.id = auth.uid() and p.active = true;

  if coalesce(v_role, '') not in ('master', 'recepcao', 'profissional') then
    raise exception 'Perfil sem acesso à fila administrativa' using errcode = '42501';
  end if;

  select s.version into v_version
  from app_private.favmed_queue_state s
  where s.singleton = true;

  return coalesce(v_version, 0);
end;
$function$;

revoke all on function app_private.favmed_get_queue_version() from public, anon;
grant execute on function app_private.favmed_get_queue_version() to authenticated;

create or replace function public.favmed_get_queue_version()
returns bigint
language sql
stable
set search_path to ''
as $function$
  select app_private.favmed_get_queue_version();
$function$;

revoke all on function public.favmed_get_queue_version() from public, anon;
grant execute on function public.favmed_get_queue_version() to authenticated;

-- Keep the public RPC contract unchanged while making its queue read an indexed
-- lookup of the prebuilt projection instead of parsing the large source JSONB.
create or replace function public.favmed_get_public_queue(p_day text)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'pg_catalog'
as $function$
declare
  v_role text;
  v_today date := app_private.favmed_local_day();
  v_public_queue jsonb;
  v_version bigint;
begin
  if auth.uid() is not null then
    select p.role into v_role
    from public.profiles p
    where p.id = auth.uid() and p.active = true;

    if v_role is null or v_role not in ('master', 'recepcao') then
      raise exception 'A tela de chamadas deve ser aberta pela recepção'
        using errcode = '42501';
    end if;
  end if;

  if p_day is null
     or p_day !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
     or p_day <> v_today::text then
    raise exception 'A tela de chamadas só pode consultar o dia atual'
      using errcode = '22023';
  end if;

  select q.queue into v_public_queue
  from app_private.favmed_public_queue_days q
  where q.service_day = v_today;

  select s.version into v_version
  from app_private.favmed_queue_state s
  where s.singleton = true;

  return jsonb_build_object(
    'queue', coalesce(v_public_queue, '[]'::jsonb),
    'version', coalesce(v_version, 0)
  );
end;
$function$;

-- Keep the dedicated anonymous display client as the only caller.
revoke all on function public.favmed_get_public_queue(text) from public, authenticated;
grant execute on function public.favmed_get_public_queue(text) to anon;
