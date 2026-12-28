-- =====================================================================
--  Event Hub: PIN lockout fix (run once in the run-of-show Supabase project)
--  SQL Editor > New query > paste this whole file > Run. Safe to re-run.
--
--  Before: 8 wrong PINs from anyone locked out ALL staff for 5 minutes.
--  After:
--   * Signing in gives a device its own private key. Signed-in devices use the
--     key instead of the PIN, so wrong PINs can never interrupt them.
--   * 10 wrong PINs in 5 minutes pauses NEW sign-ins from that network only.
--   * 100 wrong PINs in 5 minutes across all networks pauses all NEW sign-ins.
--   * Changing or turning off a PIN signs out every device using that level.
--
--  Your PINs, run of show, teams and check-ins are not touched.
-- =====================================================================
begin;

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

commit;

-- You should see: PIN lockout fix installed
select 'PIN lockout fix installed' as result;
