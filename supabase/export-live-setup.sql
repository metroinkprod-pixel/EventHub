-- Read-only. Copies the live database's setup (tables, functions, permissions) as text so it
-- can be saved in the repo. It does not include PINs, names or any other data.
-- SQL Editor > New query > paste > Run, then copy the single result cell.
select concat_ws(E'\n\n',
  (select string_agg(format('-- TABLE %s: %s', c.relname, d.cols), E'\n' order by c.relname)
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
     cross join lateral (select string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod)
         || case when a.attnotnull then ' not null' else '' end
         || coalesce(' default ' || pg_get_expr(f.adbin, f.adrelid), ''), ', ' order by a.attnum) as cols
       from pg_attribute a left join pg_attrdef f on f.adrelid = a.attrelid and f.adnum = a.attnum
       where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped) d
    where n.nspname = 'public' and c.relkind = 'r'),
  (select string_agg(format('-- RULE %s.%s: %s', conrelid::regclass, conname, pg_get_constraintdef(oid)), E'\n' order by conrelid::regclass::text, conname)
     from pg_constraint where connamespace = 'public'::regnamespace and conrelid <> 0),
  (select string_agg(format('-- ACCESS %s: row security %s, anon can read %s', relname, relrowsecurity, has_table_privilege('anon', oid, 'select')), E'\n' order by relname)
     from pg_class where relnamespace = 'public'::regnamespace and relkind = 'r'),
  (select string_agg('-- INDEX ' || indexdef, E'\n' order by indexname) from pg_indexes where schemaname = 'public'),
  (select string_agg(format('-- POLICY %s.%s: %s to %s using %s check %s', tablename, policyname, cmd, roles, qual, with_check), E'\n')
     from pg_policies where schemaname = 'public'),
  (select string_agg(pg_get_functiondef(p.oid) || E';\n-- anon can call: ' || has_function_privilege('anon', p.oid, 'execute'), E'\n\n' order by p.proname)
     from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f' and (p.proname like 'ops\_%' or p.proname like 'pug\_%'))
) as live_setup;
