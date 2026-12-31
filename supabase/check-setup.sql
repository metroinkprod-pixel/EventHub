-- Read-only check. SQL Editor > New query > paste > Run. Every row should say OK.
select 'PIN lockout fix installed' as "check",
       case when to_regprocedure('public.ops_sign_out(text)') is not null
             and to_regclass('public.ops_sessions') is not null then 'OK' else 'NOT YET: run pin-lockout-fix.sql' end as result
union all
select 'Team picker installed',
       case when to_regprocedure('public.ops_public_teams()') is not null then 'OK' else 'NOT YET: run team-picker.sql' end
union all
select 'Private: ' || c.relname,
       case when c.relrowsecurity and not exists (select 1 from pg_policies p where p.schemaname = 'public' and p.tablename = c.relname)
            then 'OK' else 'PROBLEM: people may be able to read this without a PIN' end
  from pg_class c
 where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and (c.relname like 'ops\_%' or c.relname = 'pug_tokens');
