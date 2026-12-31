-- =====================================================================
--  Event Hub (staff tools): Supabase setup for Run of Show + Check-in
--
--  Use a SEPARATE Supabase project from the matchmaker. (The matchmaker's
--  schema.sql deletes functions starting with "_", "staff_" or "player_",
--  so the two must never share a project.) Everything here is prefixed
--  "ops_" as an extra safety measure.
--
--  Paste this whole file into Supabase > SQL Editor > New query > Run.
--  BEFORE THE FIRST RUN: set the OWNER PIN on the line marked >>> OWNER PIN <<<.
--  The owner then sets the Staff and Volunteer PINs in the app
--  (Run of show > Tools > PINs).
--
--  Three levels:
--    Volunteer: check-in, and their own shifts in "My shifts"
--    Staff:     everything else (run of show, editing teams, imports, delays)
--    Owner:     deleting, resetting, replacing imports, changing PINs
--
--  Safe to re-run for updates: it keeps your data and your PIN (tables use
--  "create if not exists"). To wipe everything, use the in-app reset
--  buttons or drop the ops_ tables yourself.
--
--  PRIVACY: nothing in these tables can be read without the staff PIN.
--  Pages load data through the PIN-checked ops_*_list functions below.
-- =====================================================================

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------
--  Tables
-- ---------------------------------------------------------------------
create table if not exists public.ops_secret (
  id           int primary key default 1 check (id = 1),
  pin_hash     text not null,          -- OWNER PIN
  failed       int not null default 0,
  locked_until timestamptz
);
alter table public.ops_secret add column if not exists staff_hash text;      -- STAFF PIN (set in the app)
alter table public.ops_secret add column if not exists volunteer_hash text;  -- VOLUNTEER PIN (set in the app)

-- One row per run-of-show block
create table if not exists public.ops_ros (
  id         uuid primary key default gen_random_uuid(),
  section    text not null default 'day' check (section in ('before', 'day', 'after')),
  start_min  int check (start_min between 0 and 2879),  -- minutes after midnight (null = no time)
  end_min    int check (end_min between 0 and 2879),
  category   text not null default '',
  task       text not null,
  owner      text not null default '',
  notes      text not null default '',
  status     text not null default 'todo' check (status in ('todo', 'live', 'done', 'skipped')),
  added      boolean not null default false,               -- not from the original sheet
  source     text not null default 'manual' check (source in ('sheet', 'manual')),
  sort       int not null default 0,
  updated_at timestamptz not null default now()
);

create table if not exists public.ops_teams (
  id            uuid primary key default gen_random_uuid(),
  name          text not null,
  grp           text not null default '',      -- wave / pool / bracket, e.g. "Wave A"
  captain       text not null default '',
  contact       text not null default '',      -- Discord handle, phone, etc.
  switch2       text not null default '',      -- '', 'bringing', 'needs', 'lent'
  notes         text not null default '',
  status        text not null default 'expected' check (status in ('expected', 'checked_in', 'no_show')),
  checked_in_at timestamptz,
  paid          boolean not null default false,
  source        text not null default 'manual',
  sort          int not null default 0,
  updated_at    timestamptz not null default now()
);
create unique index if not exists ops_teams_name_key on public.ops_teams (lower(name));

create table if not exists public.ops_players (
  id         uuid primary key default gen_random_uuid(),
  team_id    uuid not null references public.ops_teams(id) on delete cascade,
  name       text not null,
  present    boolean not null default false,
  sort       int not null default 0,
  updated_at timestamptz not null default now()
);
create index if not exists ops_players_team on public.ops_players (team_id);

-- ---------------------------------------------------------------------
--  Security: no direct access at all. Reading and changing data both go
--  through the PIN-checked functions below.
-- ---------------------------------------------------------------------
alter table public.ops_secret  enable row level security;
alter table public.ops_ros     enable row level security;
alter table public.ops_teams   enable row level security;
alter table public.ops_players enable row level security;

-- Remove the public "view" access from earlier versions of this file.
drop policy if exists "ops view" on public.ops_ros;
drop policy if exists "ops view" on public.ops_teams;
drop policy if exists "ops view" on public.ops_players;
revoke all on public.ops_secret, public.ops_ros, public.ops_teams, public.ops_players from anon, authenticated;

-- >>> OWNER PIN <<<  Change 'CHANGE-ME-123456' to your owner PIN (6+ digits recommended).
-- Only sets the PIN the first time. If you set up an earlier version, your old staff PIN
-- is now the OWNER PIN. Set Staff and Volunteer PINs in the app (Run of show > Tools).
insert into public.ops_secret (id, pin_hash)
values (1, extensions.crypt('CHANGE-ME-123456', extensions.gen_salt('bf')))
on conflict (id) do nothing;

-- ---------------------------------------------------------------------
--  PIN check, signed-in devices and wrong-PIN limits
-- ---------------------------------------------------------------------
-- >>> pin-security (this block is also in ops-setup.sql; keep them the same)
create table if not exists public.ops_sessions (
  token_hash text primary key,          -- the key itself is only on the device
  role       text not null check (role in ('owner', 'staff', 'volunteer')),
  created_at timestamptz not null default now()
);
create table if not exists public.ops_pin_attempts (
  id     bigint generated always as identity primary key,
  client text not null,                 -- scrambled network address, deleted after a day
  at     timestamptz not null default clock_timestamp()
);
create index if not exists ops_pin_attempts_at on public.ops_pin_attempts (at);
alter table public.ops_sessions     enable row level security;
alter table public.ops_pin_attempts enable row level security;
revoke all on public.ops_sessions, public.ops_pin_attempts from anon, authenticated;

-- Which network is this request from?
create or replace function public.ops__client()
returns text language plpgsql stable
set search_path = public, extensions as $$
declare h jsonb;
begin
  h := nullif(current_setting('request.headers', true), '')::jsonb;
  return encode(digest(coalesce(nullif(h->>'cf-connecting-ip', ''),
    nullif(trim(split_part(h->>'x-forwarded-for', ',', 1)), ''), 'unknown'), 'sha256'), 'hex');
end $$;
revoke all on function public.ops__client() from public, anon, authenticated;

-- Which level does this PIN, or this signed-in device's key, unlock?
-- Returns 'owner' | 'staff' | 'volunteer' | 'bad_pin' | 'locked'. Never raises, so failures are saved.
create or replace function public.ops__role(p_pin text)
returns text language plpgsql security definer
set search_path = public, extensions as $$
declare s public.ops_secret; v text := coalesce(p_pin, ''); r text; c text; a bigint; since timestamptz;
begin
  if v = '' then return 'bad_pin'; end if;

  -- Signed-in device: never affected by wrong PINs.
  if v ~ '^dt_[0-9a-f]{64}$' then
    select role into r from public.ops_sessions where token_hash = encode(digest(v, 'sha256'), 'hex');
    return coalesce(r, 'bad_pin');
  end if;

  -- Typed PIN: one at a time, so guesses can't slip past the limit together.
  perform pg_advisory_xact_lock(hashtext('ops_pin_check'));
  c := ops__client(); since := clock_timestamp() - interval '5 minutes';
  delete from public.ops_pin_attempts where at < clock_timestamp() - interval '1 day';
  if (select count(*) from public.ops_pin_attempts where client = c and at > since) >= 10
     or (select count(*) from public.ops_pin_attempts where at > since) >= 100 then
    return 'locked';
  end if;
  -- Count the try first, then take it back if the PIN is right.
  insert into public.ops_pin_attempts (client) values (c) returning id into a;
  select * into s from public.ops_secret where id = 1;
  if s.id is null then return 'bad_pin'; end if;
  if s.pin_hash = crypt(v, s.pin_hash) then r := 'owner';
  elsif s.staff_hash is not null and s.staff_hash = crypt(v, s.staff_hash) then r := 'staff';
  elsif s.volunteer_hash is not null and s.volunteer_hash = crypt(v, s.volunteer_hash) then r := 'volunteer';
  end if;
  if r is null then return 'bad_pin'; end if;
  delete from public.ops_pin_attempts where id = a;
  return r;
end $$;
revoke all on function public.ops__role(text) from public, anon, authenticated;

-- Sign in. A correct PIN also returns this device's key.
create or replace function public.ops_verify(p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__role(p_pin); k text;
begin
  if r not in ('owner', 'staff', 'volunteer') then return jsonb_build_object('ok', false, 'error', r); end if;
  if p_pin ~ '^dt_[0-9a-f]{64}$' then return jsonb_build_object('ok', true, 'role', r); end if;
  k := 'dt_' || encode(gen_random_bytes(32), 'hex');
  insert into public.ops_sessions (token_hash, role) values (encode(digest(k, 'sha256'), 'hex'), r);
  return jsonb_build_object('ok', true, 'role', r, 'token', k);
end $$;

-- Log out: this device's key stops working.
create or replace function public.ops_sign_out(p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  delete from public.ops_sessions where token_hash = encode(digest(coalesce(p_pin, ''), 'sha256'), 'hex');
  return jsonb_build_object('ok', true);
end $$;
grant execute on function public.ops_verify(text), public.ops_sign_out(text) to anon, authenticated;

-- Changing or turning off a PIN signs out the devices on that level.
create or replace function public.ops__pin_changed()
returns trigger language plpgsql security definer set search_path = public, extensions as $$
begin
  delete from public.ops_sessions where
    (role = 'owner'     and new.pin_hash       is distinct from old.pin_hash) or
    (role = 'staff'     and new.staff_hash     is distinct from old.staff_hash) or
    (role = 'volunteer' and new.volunteer_hash is distinct from old.volunteer_hash);
  return null;
end $$;
revoke all on function public.ops__pin_changed() from public, anon, authenticated;
drop trigger if exists ops_pin_changed on public.ops_secret;
create trigger ops_pin_changed after update on public.ops_secret
  for each row execute function public.ops__pin_changed();
-- <<< pin-security

create or replace function public.ops__rank(p_role text)
returns int language sql immutable as $$
  select case p_role when 'owner' then 3 when 'staff' then 2 when 'volunteer' then 1 else 0 end
$$;

-- 'ok' if the PIN is at least p_min ('volunteer' | 'staff' | 'owner'), otherwise the reason.
create or replace function public.ops__need(p_pin text, p_min text)
returns text language plpgsql security definer
set search_path = public, extensions as $$
declare r text := ops__role(p_pin);
begin
  if r in ('bad_pin', 'locked') then return r; end if;
  if ops__rank(r) < ops__rank(p_min) then return 'forbidden'; end if;
  return 'ok';
end $$;
revoke all on function public.ops__role(text) from public, anon, authenticated;
revoke all on function public.ops__need(text, text) from public, anon, authenticated;
-- old single-PIN helper from earlier versions
drop function if exists public.ops__pin(text);

create or replace function public.ops__err(p text)
returns jsonb language sql immutable as $$ select jsonb_build_object('ok', false, 'error', p) $$;

-- Owner only. p_role: 'owner' | 'staff' | 'volunteer'. An empty p_new_pin turns that level off (not the owner).
drop function if exists public.ops_change_pin(text, text);
create or replace function public.ops_change_pin(p_pin text, p_role text, p_new_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'owner'); s ops_secret; v text := coalesce(p_new_pin, '');
begin
  if r <> 'ok' then return ops__err(r); end if;
  if p_role not in ('owner', 'staff', 'volunteer') then return ops__err('bad_role'); end if;
  if v = '' and p_role <> 'owner' then
    if p_role = 'staff' then update ops_secret set staff_hash = null where id = 1;
    else update ops_secret set volunteer_hash = null where id = 1; end if;
    return jsonb_build_object('ok', true);
  end if;
  if length(v) < 4 then return ops__err('pin_too_short'); end if;
  select * into s from ops_secret where id = 1;
  if (p_role <> 'owner' and s.pin_hash = crypt(v, s.pin_hash))
     or (p_role <> 'staff' and s.staff_hash is not null and s.staff_hash = crypt(v, s.staff_hash))
     or (p_role <> 'volunteer' and s.volunteer_hash is not null and s.volunteer_hash = crypt(v, s.volunteer_hash)) then
    return ops__err('pin_in_use');
  end if;
  if p_role = 'owner' then update ops_secret set pin_hash = crypt(v, gen_salt('bf')) where id = 1;
  elsif p_role = 'staff' then update ops_secret set staff_hash = crypt(v, gen_salt('bf')) where id = 1;
  else update ops_secret set volunteer_hash = crypt(v, gen_salt('bf')) where id = 1; end if;
  return jsonb_build_object('ok', true);
end $$;

-- Which levels have a PIN set (owner only; for the PIN settings screen).
create or replace function public.ops_pin_status(p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'owner'); s ops_secret;
begin
  if r <> 'ok' then return ops__err(r); end if;
  select * into s from ops_secret where id = 1;
  return jsonb_build_object('ok', true, 'staff', s.staff_hash is not null, 'volunteer', s.volunteer_hash is not null);
end $$;

-- ---------------------------------------------------------------------
--  Run of show
-- ---------------------------------------------------------------------
create or replace function public.ops__ros_fields(t public.ops_ros, f jsonb)
returns public.ops_ros language plpgsql immutable as $$
begin
  if f ? 'section'   then t.section   := coalesce(nullif(f->>'section', ''), 'day'); end if;
  if f ? 'start_min' then t.start_min := (f->>'start_min')::int; end if;
  if f ? 'end_min'   then t.end_min   := (f->>'end_min')::int; end if;
  if f ? 'category'  then t.category  := left(coalesce(f->>'category', ''), 60); end if;
  if f ? 'task' and trim(coalesce(f->>'task', '')) <> '' then t.task := left(trim(f->>'task'), 400); end if;
  if f ? 'owner'     then t.owner     := left(coalesce(f->>'owner', ''), 200); end if;
  if f ? 'notes'     then t.notes     := left(coalesce(f->>'notes', ''), 1000); end if;
  if f ? 'status'    then t.status    := coalesce(nullif(f->>'status', ''), 'todo'); end if;
  if f ? 'added'     then t.added     := coalesce((f->>'added')::boolean, false); end if;
  if f ? 'sort'      then t.sort      := coalesce((f->>'sort')::int, 0); end if;
  return t;
end $$;

-- Add (no id, or an id that doesn't exist yet) or update (existing id; only the fields sent change)
create or replace function public.ops_ros_save(p_pin text, p_row jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'staff'); t ops_ros; v_id uuid := nullif(p_row->>'id', '')::uuid;
begin
  if r <> 'ok' then return ops__err(r); end if;
  if v_id is not null then select * into t from ops_ros where id = v_id for update; end if;
  if t.id is null then
    if trim(coalesce(p_row->>'task', '')) = '' then return ops__err('empty'); end if;
    t := ops__ros_fields(row(coalesce(v_id, gen_random_uuid()), 'day', null, null, '', 'x', '', '', 'todo', false, 'manual',
                             (select coalesce(max(sort), 0) + 1 from ops_ros), now())::ops_ros, p_row);
    insert into ops_ros values (t.*) returning * into t;
  else
    t := ops__ros_fields(t, p_row);
    t.updated_at := now();
    update ops_ros set section = t.section, start_min = t.start_min, end_min = t.end_min, category = t.category,
      task = t.task, owner = t.owner, notes = t.notes, status = t.status, added = t.added, sort = t.sort,
      updated_at = t.updated_at
    where id = t.id returning * into t;
  end if;
  return jsonb_build_object('ok', true, 'row', to_jsonb(t));
end $$;

create or replace function public.ops_ros_delete(p_pin text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'owner');
begin
  if r <> 'ok' then return ops__err(r); end if;
  delete from ops_ros where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- Import rows pasted from Google Sheets.
-- p_mode 'replace': deletes rows that came from a previous sheet import, keeps tasks added in the app.
-- p_mode 'append' : adds the rows to what's there.
create or replace function public.ops_ros_import(p_pin text, p_rows jsonb, p_mode text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'staff'); x jsonb; n int := 0; base int;
begin
  if r <> 'ok' then return ops__err(r); end if;
  if jsonb_typeof(p_rows) <> 'array' then return ops__err('bad_rows'); end if;
  if p_mode = 'replace' then
    r := ops__need(p_pin, 'owner'); if r <> 'ok' then return ops__err(r); end if;
    delete from ops_ros where source = 'sheet';
  end if;
  select coalesce(max(sort), 0) into base from ops_ros;
  for x in select * from jsonb_array_elements(p_rows) loop
    if trim(coalesce(x->>'task', '')) = '' then continue; end if;
    n := n + 1;
    insert into ops_ros (section, start_min, end_min, category, task, owner, notes, status, added, source, sort)
    values (coalesce(nullif(x->>'section', ''), 'day'), (x->>'start_min')::int, (x->>'end_min')::int,
            left(coalesce(x->>'category', ''), 60), left(trim(x->>'task'), 400), left(coalesce(x->>'owner', ''), 200),
            left(coalesce(x->>'notes', ''), 1000), coalesce(nullif(x->>'status', ''), 'todo'),
            coalesce((x->>'added')::boolean, false), 'sheet', base + n);
  end loop;
  return jsonb_build_object('ok', true, 'count', n);
end $$;

-- Running late? Push every unfinished block that starts at/after p_from by p_delta minutes (negative pulls earlier).
create or replace function public.ops_ros_shift(p_pin text, p_from int, p_delta int)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'staff'); n int;
begin
  if r <> 'ok' then return ops__err(r); end if;
  if abs(coalesce(p_delta, 0)) > 600 then return ops__err('too_big'); end if;
  update ops_ros set
    start_min = greatest(0, least(2879, start_min + p_delta)),
    end_min   = case when end_min is null then null else greatest(0, least(2879, end_min + p_delta)) end,
    updated_at = now()
  where section = 'day' and start_min is not null and start_min >= p_from and status in ('todo', 'live');
  get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'count', n);
end $$;

CREATE OR REPLACE FUNCTION public.ops_ros_reset(p_pin text, p_mode text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'owner');
begin
  if r <> 'ok' then return ops__err(r); end if;
  if p_mode = 'statuses' then update ops_ros set status = 'todo', updated_at = now() where status <> 'todo';
  elsif p_mode = 'everything' then delete from ops_ros where true;
  else return ops__err('bad_mode'); end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
--  Check-in
-- ---------------------------------------------------------------------
create or replace function public.ops_team_save(p_pin text, p_team jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'volunteer'); t ops_teams; v_id uuid := nullif(p_team->>'id', '')::uuid; v_name text := trim(coalesce(p_team->>'name', ''));
begin
  if r <> 'ok' then return ops__err(r); end if;
  -- Volunteers can only flag Switch 2s; everything else needs staff.
  if v_id is null or exists (select 1 from jsonb_object_keys(p_team) k where k not in ('id', 'switch2')) then
    r := ops__need(p_pin, 'staff'); if r <> 'ok' then return ops__err(r); end if;
  end if;
  if v_id is not null then select * into t from ops_teams where id = v_id for update; end if;
  if t.id is null then
    if v_name = '' then return ops__err('empty'); end if;
    if exists (select 1 from ops_teams where lower(name) = lower(v_name)) then return ops__err('name_taken'); end if;
    insert into ops_teams (name, grp, captain, contact, switch2, notes, paid, sort)
    values (left(v_name, 80), left(coalesce(p_team->>'grp', ''), 40), left(coalesce(p_team->>'captain', ''), 80),
            left(coalesce(p_team->>'contact', ''), 120), left(coalesce(p_team->>'switch2', ''), 20),
            left(coalesce(p_team->>'notes', ''), 500), coalesce((p_team->>'paid')::boolean, false),
            (select coalesce(max(sort), 0) + 1 from ops_teams))
    returning * into t;
  else
    if p_team ? 'name' and v_name <> '' and lower(v_name) <> lower(t.name)
       and exists (select 1 from ops_teams where lower(name) = lower(v_name) and id <> t.id) then
      return ops__err('name_taken');
    end if;
    update ops_teams set
      name    = case when p_team ? 'name' and v_name <> '' then left(v_name, 80) else name end,
      grp     = case when p_team ? 'grp' then left(coalesce(p_team->>'grp', ''), 40) else grp end,
      captain = case when p_team ? 'captain' then left(coalesce(p_team->>'captain', ''), 80) else captain end,
      contact = case when p_team ? 'contact' then left(coalesce(p_team->>'contact', ''), 120) else contact end,
      switch2 = case when p_team ? 'switch2' then left(coalesce(p_team->>'switch2', ''), 20) else switch2 end,
      notes   = case when p_team ? 'notes' then left(coalesce(p_team->>'notes', ''), 500) else notes end,
      paid    = case when p_team ? 'paid' then coalesce((p_team->>'paid')::boolean, false) else paid end,
      status  = case when p_team ? 'status' then p_team->>'status' else status end,
      checked_in_at = case when p_team ? 'status' then
                        case when p_team->>'status' = 'checked_in' then coalesce(checked_in_at, now()) else null end
                      else checked_in_at end,
      updated_at = now()
    where id = t.id returning * into t;
  end if;
  return jsonb_build_object('ok', true, 'team', to_jsonb(t));
end $$;

create or replace function public.ops_team_delete(p_pin text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'owner');
begin
  if r <> 'ok' then return ops__err(r); end if;
  delete from ops_teams where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- Check a team in or out. Checking in also marks the chosen players present (p_players = list of ids, or null for all).
create or replace function public.ops_team_checkin(p_pin text, p_id uuid, p_status text, p_players jsonb default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'volunteer');
begin
  if r <> 'ok' then return ops__err(r); end if;
  if p_status not in ('expected', 'checked_in', 'no_show') then return ops__err('bad_status'); end if;
  update ops_teams set status = p_status,
    checked_in_at = case when p_status = 'checked_in' then coalesce(checked_in_at, now()) else null end,
    updated_at = now()
  where id = p_id;
  if p_status = 'checked_in' then
    update ops_players set present = true, updated_at = now()
     where team_id = p_id and (p_players is null or id::text in (select jsonb_array_elements_text(p_players)));
  elsif p_status = 'expected' then
    update ops_players set present = false, updated_at = now() where team_id = p_id;
  end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.ops_player_save(p_pin text, p_player jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'volunteer'); p ops_players; v_id uuid := nullif(p_player->>'id', '')::uuid;
begin
  if r <> 'ok' then return ops__err(r); end if;
  -- Volunteers can mark players here / not here; adding or renaming needs staff.
  if v_id is null or exists (select 1 from jsonb_object_keys(p_player) k where k not in ('id', 'present')) then
    r := ops__need(p_pin, 'staff'); if r <> 'ok' then return ops__err(r); end if;
  end if;
  if v_id is null then
    if trim(coalesce(p_player->>'name', '')) = '' then return ops__err('empty'); end if;
    insert into ops_players (team_id, name, present, sort)
    values ((p_player->>'team_id')::uuid, left(trim(p_player->>'name'), 80), coalesce((p_player->>'present')::boolean, false),
            (select coalesce(max(sort), 0) + 1 from ops_players where team_id = (p_player->>'team_id')::uuid))
    returning * into p;
  else
    update ops_players set
      name    = case when p_player ? 'name' and trim(coalesce(p_player->>'name', '')) <> '' then left(trim(p_player->>'name'), 80) else name end,
      present = case when p_player ? 'present' then coalesce((p_player->>'present')::boolean, false) else present end,
      updated_at = now()
    where id = v_id returning * into p;
  end if;
  return jsonb_build_object('ok', true, 'player', to_jsonb(p));
end $$;

create or replace function public.ops_player_delete(p_pin text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'staff');
begin
  if r <> 'ok' then return ops__err(r); end if;
  delete from ops_players where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- Import teams from a Google Sheet paste or from start.gg.
-- p_teams: [{name, grp, captain, contact, switch2, notes, paid, players: ["a","b",...]}]
-- p_mode 'merge'  : adds new teams, fills in details and missing players on existing ones (matched by name). Keeps check-ins.
-- p_mode 'replace': deletes all teams and players first.
CREATE OR REPLACE FUNCTION public.ops_teams_import(p_pin text, p_teams jsonb, p_mode text, p_source text DEFAULT 'sheet'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'staff'); x jsonb; pn text; t ops_teams; added int := 0; updated int := 0; base int;
begin
  if r <> 'ok' then return ops__err(r); end if;
  if jsonb_typeof(p_teams) <> 'array' then return ops__err('bad_rows'); end if;
  if p_mode = 'replace' then
    r := ops__need(p_pin, 'owner'); if r <> 'ok' then return ops__err(r); end if;
    delete from ops_teams where true;
  end if;
  select coalesce(max(sort), 0) into base from ops_teams;
  for x in select * from jsonb_array_elements(p_teams) loop
    if trim(coalesce(x->>'name', '')) = '' then continue; end if;
    t := null;
    select * into t from ops_teams where lower(name) = lower(trim(x->>'name'));
    if t.id is null then
      base := base + 1; added := added + 1;
      insert into ops_teams (name, grp, captain, contact, switch2, notes, paid, source, sort)
      values (left(trim(x->>'name'), 80), left(coalesce(x->>'grp', ''), 40), left(coalesce(x->>'captain', ''), 80),
              left(coalesce(x->>'contact', ''), 120), left(coalesce(x->>'switch2', ''), 20), left(coalesce(x->>'notes', ''), 500),
              coalesce((x->>'paid')::boolean, false), left(coalesce(p_source, 'sheet'), 20), base)
      returning * into t;
    else
      updated := updated + 1;
      update ops_teams set
        grp     = coalesce(nullif(x->>'grp', ''), grp),
        captain = coalesce(nullif(x->>'captain', ''), captain),
        contact = coalesce(nullif(x->>'contact', ''), contact),
        switch2 = coalesce(nullif(x->>'switch2', ''), switch2),
        notes   = coalesce(nullif(x->>'notes', ''), notes),
        paid    = paid or coalesce((x->>'paid')::boolean, false),
        updated_at = now()
      where id = t.id;
    end if;
    if jsonb_typeof(x->'players') = 'array' then
      for pn in select trim(v) from jsonb_array_elements_text(x->'players') v loop
        if pn <> '' and not exists (select 1 from ops_players where team_id = t.id and lower(name) = lower(pn)) then
          insert into ops_players (team_id, name, sort)
          values (t.id, left(pn, 80), (select coalesce(max(sort), 0) + 1 from ops_players where team_id = t.id));
        end if;
      end loop;
    end if;
  end loop;
  return jsonb_build_object('ok', true, 'added', added, 'updated', updated);
end $$;

CREATE OR REPLACE FUNCTION public.ops_checkin_reset(p_pin text, p_mode text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'owner');
begin
  if r <> 'ok' then return ops__err(r); end if;
  if p_mode = 'statuses' then
    update ops_teams set status = 'expected', checked_in_at = null, updated_at = now() where true;
    update ops_players set present = false, updated_at = now() where true;
  elsif p_mode = 'everything' then delete from ops_teams where true;
  else return ops__err('bad_mode'); end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
--  Reading (PIN required)
-- ---------------------------------------------------------------------
create or replace function public.ops_ros_list(p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'staff');
begin
  if r <> 'ok' then return ops__err(r); end if;
  return jsonb_build_object('ok', true,
    'rows', coalesce((select jsonb_agg(to_jsonb(x) order by x.sort) from ops_ros x), '[]'::jsonb));
end $$;

CREATE OR REPLACE FUNCTION public.ops_checkin_list(p_pin text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'volunteer');
begin
  if r <> 'ok' then return ops__err(r); end if;
  return jsonb_build_object('ok', true,
    'teams',   coalesce((select jsonb_agg(to_jsonb(t) order by t.sort) from ops_teams t), '[]'::jsonb),
    'players', coalesce((select jsonb_agg(to_jsonb(p) order by p.sort) from ops_players p), '[]'::jsonb),
    'attendees', coalesce((select jsonb_agg(to_jsonb(a) order by a.sort) from ops_attendees a), '[]'::jsonb));
end $$;

-- Cheap "has anything changed?" check the pages poll every few seconds.
CREATE OR REPLACE FUNCTION public.ops_version(p_pin text, p_scope text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'volunteer'); v text;
begin
  if r <> 'ok' then return ops__err(r); end if;
  if p_scope = 'ros' then
    select count(*) || '/' || coalesce(max(updated_at)::text, '') into v from ops_ros;
  else
    select (select count(*) || '/' || coalesce(max(updated_at)::text, '') from ops_teams) || '|' ||
           (select count(*) || '/' || coalesce(max(updated_at)::text, '') from ops_players) || '|' ||
           (select count(*) || '/' || coalesce(max(updated_at)::text, '') from ops_attendees) into v;
  end if;
  return jsonb_build_object('ok', true, 'v', v);
end $$;

-- ---------------------------------------------------------------------
--  My shifts (volunteers and up)
-- ---------------------------------------------------------------------
-- Owner names only, so a volunteer can pick their own name.
create or replace function public.ops_ros_people(p_pin text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'volunteer');
begin
  if r <> 'ok' then return ops__err(r); end if;
  return jsonb_build_object('ok', true,
    'owners', coalesce((select jsonb_agg(distinct owner) from ops_ros where owner <> ''), '[]'::jsonb));
end $$;

create or replace function public.ops__like(p_name text)
returns text language sql immutable as $$
  select '%' || replace(replace(replace(trim(coalesce(p_name, '')), '\', '\\'), '%', '\%'), '_', '\_') || '%'
$$;

-- Blocks whose owner mentions this name.
create or replace function public.ops_ros_mine(p_pin text, p_name text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__need(p_pin, 'volunteer');
begin
  if r <> 'ok' then return ops__err(r); end if;
  if length(trim(coalesce(p_name, ''))) < 2 then return jsonb_build_object('ok', true, 'rows', '[]'::jsonb); end if;
  return jsonb_build_object('ok', true,
    'rows', coalesce((select jsonb_agg(to_jsonb(x) order by x.sort) from ops_ros x where x.owner ilike ops__like(p_name)), '[]'::jsonb));
end $$;

-- Mark one of your own blocks done / in progress / to do. Staff can mark any block.
create or replace function public.ops_ros_mark(p_pin text, p_id uuid, p_status text, p_name text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__role(p_pin); t ops_ros;
begin
  if ops__rank(r) = 0 then return ops__err(r); end if;
  if p_status not in ('todo', 'live', 'done', 'skipped') then return ops__err('bad_status'); end if;
  update ops_ros set status = p_status, updated_at = now()
   where id = p_id and (ops__rank(r) >= 2 or (length(trim(coalesce(p_name, ''))) >= 2 and owner ilike ops__like(p_name)))
  returning * into t;
  if t.id is null then return ops__err('forbidden'); end if;
  return jsonb_build_object('ok', true, 'row', to_jsonb(t));
end $$;

-- Small summary for the hub home page.
create or replace function public.ops_summary(p_pin text, p_now int)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r text := ops__role(p_pin);
begin
  if ops__rank(r) = 0 then return ops__err(r); end if;
  return jsonb_build_object('ok', true, 'role', r,
    'live', case when ops__rank(r) >= 2 then coalesce((select jsonb_agg(task order by start_min) from ops_ros
              where status = 'live' or (status = 'todo' and section = 'day' and start_min is not null
                    and start_min <= p_now and p_now < coalesce(end_min, start_min + 15))), '[]'::jsonb) else '[]'::jsonb end,
    'teams', (select count(*) from ops_teams),
    'checked_in', (select count(*) from ops_teams where status = 'checked_in'));
end $$;

-- ---------------------------------------------------------------------
--  Front desk attendees + commentator info
-- ---------------------------------------------------------------------
create table if not exists public.ops_attendees (
  id            uuid primary key default gen_random_uuid(),
  name          text not null,
  kind          text not null default 'competitor' check (kind in ('competitor', 'spectator')),
  team          text not null default '',
  contact       text not null default '',
  notes         text not null default '',
  checked_in    boolean not null default false,
  checked_in_at timestamptz,
  source        text not null default 'manual',
  sort          int not null default 0,
  updated_at    timestamptz not null default now(),
  switch2       text not null default ''      -- '', 'bringing', 'needs', 'lent', 'none'
);
create index if not exists ops_attendees_name on public.ops_attendees (lower(name));

create table if not exists public.ops_caster_teams (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  avg_place  text not null default '',
  newcomers  text not null default '',
  fun_fact   text not null default '',
  players    jsonb not null default '[]',     -- [{name, weapon, role, pronouns}]
  sort       int not null default 0,
  updated_at timestamptz not null default now()
);
create unique index if not exists ops_caster_teams_name on public.ops_caster_teams (lower(trim(name)));
alter table public.ops_attendees    enable row level security;
alter table public.ops_caster_teams enable row level security;
revoke all on public.ops_attendees, public.ops_caster_teams from anon, authenticated;

CREATE OR REPLACE FUNCTION public.ops_attendee_checkin(p_pin text, p_id uuid, p_in boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'volunteer'); a ops_attendees;
begin
  if r <> 'ok' then return ops__err(r); end if;
  update ops_attendees set checked_in = coalesce(p_in, true),
         checked_in_at = case when coalesce(p_in, true) then coalesce(checked_in_at, now()) else null end, updated_at = now()
   where id = p_id returning * into a;
  if a.id is null then return ops__err('not_found'); end if;
  if a.kind = 'competitor' then
    update ops_players p set present = coalesce(p_in, true), updated_at = now()
     where lower(trim(p.name)) = lower(trim(a.name))
       and (a.team = '' or p.team_id in (select id from ops_teams where lower(name) = lower(a.team)));
  end if;
  return jsonb_build_object('ok', true, 'attendee', to_jsonb(a));
end $$;

CREATE OR REPLACE FUNCTION public.ops_attendee_delete(p_pin text, p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'staff');
begin
  if r <> 'ok' then return ops__err(r); end if;
  delete from ops_attendees where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

CREATE OR REPLACE FUNCTION public.ops_attendee_save(p_pin text, p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'volunteer'); v_id uuid := nullif(p->>'id', '')::uuid; a ops_attendees; v_name text := trim(coalesce(p->>'name', ''));
        v_sw text := case when p->>'switch2' in ('', 'bringing', 'needs', 'lent', 'none') then p->>'switch2' else null end;
begin
  if r <> 'ok' then return ops__err(r); end if;
  if v_id is null then
    if v_name = '' then return ops__err('empty'); end if;
    insert into ops_attendees (name, kind, team, contact, notes, switch2, checked_in, checked_in_at, source, sort)
    values (left(v_name, 80), case when p->>'kind' = 'spectator' then 'spectator' else 'competitor' end,
            left(coalesce(p->>'team', ''), 80), left(coalesce(p->>'contact', ''), 120), left(coalesce(p->>'notes', ''), 500), coalesce(v_sw, ''),
            coalesce((p->>'checked_in')::boolean, false), case when coalesce((p->>'checked_in')::boolean, false) then now() end,
            case when p->>'source' = 'walkup' then 'walkup' else 'manual' end,
            (select coalesce(max(sort), 0) + 1 from ops_attendees))
    returning * into a;
  else
    if exists (select 1 from jsonb_object_keys(p) k where k not in ('id', 'notes', 'switch2')) then
      r := ops__need(p_pin, 'staff'); if r <> 'ok' then return ops__err(r); end if;
    end if;
    update ops_attendees set
      name    = case when p ? 'name' and v_name <> '' then left(v_name, 80) else name end,
      kind    = case when p ? 'kind' then case when p->>'kind' = 'spectator' then 'spectator' else 'competitor' end else kind end,
      team    = case when p ? 'team' then left(coalesce(p->>'team', ''), 80) else team end,
      contact = case when p ? 'contact' then left(coalesce(p->>'contact', ''), 120) else contact end,
      notes   = case when p ? 'notes' then left(coalesce(p->>'notes', ''), 500) else notes end,
      switch2 = case when p ? 'switch2' and v_sw is not null then v_sw else switch2 end,
      updated_at = now()
    where id = v_id returning * into a;
  end if;
  return jsonb_build_object('ok', true, 'attendee', to_jsonb(a));
end $$;

CREATE OR REPLACE FUNCTION public.ops_attendees_from_teams(p_pin text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'staff'); n int;
begin
  if r <> 'ok' then return ops__err(r); end if;
  with ins as (
    insert into ops_attendees (name, kind, team, source, sort)
    select p.name, 'competitor', t.name, 'teams', (select coalesce(max(sort), 0) from ops_attendees) + row_number() over (order by t.sort, p.sort)
      from ops_players p join ops_teams t on t.id = p.team_id
     where not exists (select 1 from ops_attendees a where lower(trim(a.name)) = lower(trim(p.name)))
    returning 1)
  select count(*) into n from ins;
  return jsonb_build_object('ok', true, 'added', n);
end $$;

CREATE OR REPLACE FUNCTION public.ops_attendees_import(p_pin text, p_rows jsonb, p_mode text, p_source text DEFAULT 'sheet'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'staff'); x jsonb; added int := 0; updated int := 0; base int; v_id uuid;
begin
  if r <> 'ok' then return ops__err(r); end if;
  if jsonb_typeof(p_rows) <> 'array' then return ops__err('bad_rows'); end if;
  if p_mode = 'replace' then
    r := ops__need(p_pin, 'owner'); if r <> 'ok' then return ops__err(r); end if;
    delete from ops_attendees where true;
  end if;
  select coalesce(max(sort), 0) into base from ops_attendees;
  for x in select * from jsonb_array_elements(p_rows) loop
    continue when trim(coalesce(x->>'name', '')) = '';
    select id into v_id from ops_attendees where lower(trim(name)) = lower(trim(x->>'name'))
       and (coalesce(x->>'team', '') = '' or team = '' or lower(team) = lower(x->>'team')) limit 1;
    if v_id is null then
      base := base + 1; added := added + 1;
      insert into ops_attendees (name, kind, team, contact, notes, switch2, source, sort)
      values (left(trim(x->>'name'), 80), case when x->>'kind' = 'spectator' then 'spectator' else 'competitor' end,
              left(coalesce(x->>'team', ''), 80), left(coalesce(x->>'contact', ''), 120), left(coalesce(x->>'notes', ''), 500),
              case when x->>'switch2' in ('bringing', 'needs', 'lent', 'none') then x->>'switch2' else '' end,
              left(coalesce(p_source, 'sheet'), 20), base);
    else
      updated := updated + 1;
      update ops_attendees set
        kind    = case when coalesce(x->>'kind', '') in ('competitor', 'spectator') then x->>'kind' else kind end,
        team    = coalesce(nullif(x->>'team', ''), team),
        contact = coalesce(nullif(x->>'contact', ''), contact),
        notes   = coalesce(nullif(x->>'notes', ''), notes),
        switch2 = case when x->>'switch2' in ('bringing', 'needs', 'lent', 'none') then x->>'switch2' else switch2 end,
        updated_at = now()
      where id = v_id;
    end if;
    v_id := null;
  end loop;
  return jsonb_build_object('ok', true, 'added', added, 'updated', updated);
end $$;

CREATE OR REPLACE FUNCTION public.ops_attendees_reset(p_pin text, p_mode text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'owner');
begin
  if r <> 'ok' then return ops__err(r); end if;
  if p_mode = 'statuses' then update ops_attendees set checked_in = false, checked_in_at = null, updated_at = now() where true;
  elsif p_mode = 'everything' then delete from ops_attendees where true;
  else return ops__err('bad_mode'); end if;
  return jsonb_build_object('ok', true);
end $$;

CREATE OR REPLACE FUNCTION public.ops_casters_delete(p_pin text, p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'staff');
begin
  if r <> 'ok' then return ops__err(r); end if;
  delete from ops_caster_teams where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

CREATE OR REPLACE FUNCTION public.ops_casters_import(p_pin text, p_rows jsonb, p_mode text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'staff'); x jsonb; added int := 0; updated int := 0; base int; v_id uuid; pl jsonb;
begin
  if r <> 'ok' then return ops__err(r); end if;
  if jsonb_typeof(p_rows) <> 'array' then return ops__err('bad_rows'); end if;
  if p_mode = 'replace' then
    r := ops__need(p_pin, 'owner'); if r <> 'ok' then return ops__err(r); end if;
    delete from ops_caster_teams where true;
  end if;
  select coalesce(max(sort), 0) into base from ops_caster_teams;
  for x in select * from jsonb_array_elements(p_rows) loop
    continue when trim(coalesce(x->>'name', '')) = '';
    pl := case when jsonb_typeof(x->'players') = 'array' then x->'players' else '[]'::jsonb end;
    select id into v_id from ops_caster_teams where lower(trim(name)) = lower(trim(x->>'name'));
    if v_id is null then
      base := base + 1; added := added + 1;
      insert into ops_caster_teams (name, avg_place, newcomers, fun_fact, players, sort)
      values (left(trim(x->>'name'), 80), left(coalesce(x->>'avg_place', ''), 40), left(coalesce(x->>'newcomers', ''), 200),
              left(coalesce(x->>'fun_fact', ''), 1000), pl, base);
    else
      updated := updated + 1;
      update ops_caster_teams set avg_place = left(coalesce(x->>'avg_place', ''), 40), newcomers = left(coalesce(x->>'newcomers', ''), 200),
             fun_fact = left(coalesce(x->>'fun_fact', ''), 1000), players = pl, updated_at = now()
       where id = v_id;
    end if;
    v_id := null;
  end loop;
  return jsonb_build_object('ok', true, 'added', added, 'updated', updated);
end $$;

CREATE OR REPLACE FUNCTION public.ops_casters_list(p_pin text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'volunteer');
begin
  if r <> 'ok' then return ops__err(r); end if;
  return jsonb_build_object('ok', true,
    'teams', coalesce((select jsonb_agg(to_jsonb(t) order by t.sort, lower(t.name)) from ops_caster_teams t), '[]'::jsonb));
end $$;

CREATE OR REPLACE FUNCTION public.ops_casters_reset(p_pin text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'owner');
begin
  if r <> 'ok' then return ops__err(r); end if;
  delete from ops_caster_teams where true;
  return jsonb_build_object('ok', true);
end $$;

CREATE OR REPLACE FUNCTION public.ops_casters_version(p_pin text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $$
declare r text := ops__need(p_pin, 'volunteer');
begin
  if r <> 'ok' then return ops__err(r); end if;
  return jsonb_build_object('ok', true, 'v', (select count(*) || '/' || coalesce(max(updated_at)::text, '') from ops_caster_teams));
end $$;
grant execute on function public.ops_attendee_checkin to anon, authenticated;
grant execute on function public.ops_attendee_delete to anon, authenticated;
grant execute on function public.ops_attendee_save to anon, authenticated;
grant execute on function public.ops_attendees_from_teams to anon, authenticated;
grant execute on function public.ops_attendees_import to anon, authenticated;
grant execute on function public.ops_attendees_reset to anon, authenticated;
grant execute on function public.ops_casters_delete to anon, authenticated;
grant execute on function public.ops_casters_import to anon, authenticated;
grant execute on function public.ops_casters_list to anon, authenticated;
grant execute on function public.ops_casters_reset to anon, authenticated;
grant execute on function public.ops_casters_version to anon, authenticated;

-- Team names only, for the public team picker (same as team-picker.sql)
create or replace function public.ops_public_teams()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(trim(name) order by lower(trim(name))), '[]'::jsonb) from ops_caster_teams where trim(name) <> ''
$$;
revoke all on function public.ops_public_teams() from public;
grant execute on function public.ops_public_teams() to anon, authenticated;

-- ---------------------------------------------------------------------
--  Who can call what
-- ---------------------------------------------------------------------
revoke all on function public.ops__ros_fields(public.ops_ros, jsonb) from public, anon, authenticated;
revoke all on function public.ops__like(text) from public, anon, authenticated;
grant execute on function
  public.ops_verify(text), public.ops_change_pin(text, text, text), public.ops_pin_status(text),
  public.ops_ros_people(text), public.ops_ros_mine(text, text), public.ops_ros_mark(text, uuid, text, text),
  public.ops_ros_list(text), public.ops_checkin_list(text), public.ops_version(text, text), public.ops_summary(text, int),
  public.ops_ros_save(text, jsonb), public.ops_ros_delete(text, uuid), public.ops_ros_import(text, jsonb, text),
  public.ops_ros_shift(text, int, int), public.ops_ros_reset(text, text),
  public.ops_team_save(text, jsonb), public.ops_team_delete(text, uuid), public.ops_team_checkin(text, uuid, text, jsonb),
  public.ops_player_save(text, jsonb), public.ops_player_delete(text, uuid),
  public.ops_teams_import(text, jsonb, text, text), public.ops_checkin_reset(text, text)
to anon, authenticated;

-- ---------------------------------------------------------------------
--  Live updates: the pages check for changes every few seconds through
--  ops_version (realtime can't deliver private rows to PIN users), so the
--  tables are taken out of the realtime feed.
-- ---------------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['ops_ros', 'ops_teams', 'ops_players', 'ops_attendees', 'ops_caster_teams', 'ops_sessions', 'ops_pin_attempts'] loop
    begin execute format('alter publication supabase_realtime drop table public.%I', t);
    exception when others then null; end;
  end loop;
end $$;
