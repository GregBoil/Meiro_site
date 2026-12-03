-- Read-only metadata capture for comparing the target with the archived baseline.
-- Returns no customer rows, catalogue rows, or secret values.
begin read only;
set local statement_timeout = '8s';
set local search_path = pg_catalog;

select jsonb_build_object(
  'postgres_version', current_setting('server_version_num'),
  'relations', (
    select jsonb_agg(jsonb_build_array(c.relname, c.relkind, c.relrowsecurity) order by c.relname)
    from pg_class c where c.relnamespace='public'::regnamespace and c.relkind in ('r','p','v')
  ),
  'columns', (
    select jsonb_agg(jsonb_build_array(c.relname, a.attname, format_type(a.atttypid,a.atttypmod),
      a.attnotnull, a.attgenerated, md5(pg_get_expr(d.adbin,d.adrelid))) order by c.relname,a.attnum)
    from pg_class c join pg_attribute a on a.attrelid=c.oid
    left join pg_attrdef d on d.adrelid=c.oid and d.adnum=a.attnum
    where c.relnamespace='public'::regnamespace and c.relkind in ('r','p','v')
      and a.attnum>0 and not a.attisdropped
  ),
  'constraints', (
    select jsonb_agg(jsonb_build_array(c.relname, k.conname, pg_get_constraintdef(k.oid)) order by c.relname,k.conname)
    from pg_constraint k join pg_class c on c.oid=k.conrelid
    where c.relnamespace='public'::regnamespace
  ),
  'indexes', (
    select jsonb_agg(jsonb_build_array(tablename,indexname,md5(indexdef)) order by tablename,indexname)
    from pg_indexes where schemaname='public'
  ),
  'policies', (
    select jsonb_agg(jsonb_build_array(schemaname,tablename,policyname,cmd,permissive,
      roles,md5(qual),md5(with_check)) order by schemaname,tablename,policyname)
    from pg_policies where schemaname='public' or (schemaname='storage' and tablename='objects')
  ),
  'table_grants', (
    select jsonb_agg(jsonb_build_array(c.relname, r.name, v.privilege)
      order by c.relname,r.name,v.privilege)
    from pg_class c
    cross join (values ('anon'),('authenticated'),('service_role')) r(name)
    cross join (values ('SELECT'),('INSERT'),('UPDATE'),('DELETE'),('TRUNCATE')) v(privilege)
    where c.relnamespace='public'::regnamespace and c.relkind in ('r','p','v')
      and has_table_privilege(r.name,c.oid,v.privilege)
  ),
  'rpc', (
    select jsonb_agg(jsonb_build_array(p.proname,pg_get_function_identity_arguments(p.oid),p.prosecdef,
      has_function_privilege('anon',p.oid,'execute'),
      has_function_privilege('authenticated',p.oid,'execute'),
      has_function_privilege('service_role',p.oid,'execute'),
      md5(pg_get_functiondef(p.oid))) order by p.proname,pg_get_function_identity_arguments(p.oid))
    from pg_proc p where p.pronamespace='public'::regnamespace and p.prokind='f'
  ),
  'auth_triggers', (
    select jsonb_agg(jsonb_build_array(tgname, md5(pg_get_triggerdef(oid))) order by tgname)
    from pg_trigger where tgrelid=to_regclass('auth.users') and not tgisinternal
  ),
  'managed_extensions', (
    select jsonb_agg(jsonb_build_array(extname,extversion) order by extname)
    from pg_extension where extname in ('pg_cron','pg_net','supabase_vault')
  )
) as schema_preflight;
rollback;
