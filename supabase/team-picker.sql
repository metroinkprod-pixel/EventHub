-- Event Hub: team picker (run once in the run-of-show Supabase project). Safe to re-run.
-- Lets attendees see the team NAMES from the Casters page so they can pick theirs.
-- Players, pronouns, notes and everything else on that page stay behind the PIN.
create or replace function public.ops_public_teams()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(trim(name) order by lower(trim(name))), '[]'::jsonb) from ops_caster_teams where trim(name) <> ''
$$;
revoke all on function public.ops_public_teams() from public;
grant execute on function public.ops_public_teams() to anon, authenticated;

-- You should see how many teams people can pick from
select 'Team picker installed: ' || jsonb_array_length(public.ops_public_teams()) || ' teams' as result;
