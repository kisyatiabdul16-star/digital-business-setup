\echo '=== KHAN DIGITAL DATABASE BASELINE INVENTORY (READ ONLY) ==='
\echo 'Run only against a disposable clone or explicitly read-only connection.'
\echo 'No row-level business data is selected.'

\echo '--- 1. Non-system schemas and owners ---'
SELECT n.nspname AS schema_name, pg_get_userbyid(n.nspowner) AS owner
FROM pg_namespace n
WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
ORDER BY 1;

\echo '--- 2. Installed extensions ---'
SELECT e.extname, e.extversion, n.nspname AS schema_name
FROM pg_extension e
JOIN pg_namespace n ON n.oid=e.extnamespace
ORDER BY 1;

\echo '--- 3. Relation inventory by schema and kind ---'
SELECT n.nspname AS schema_name,
       CASE c.relkind WHEN 'r' THEN 'table' WHEN 'p' THEN 'partitioned_table'
         WHEN 'v' THEN 'view' WHEN 'm' THEN 'materialized_view'
         WHEN 'S' THEN 'sequence' WHEN 'f' THEN 'foreign_table'
         ELSE c.relkind::text END AS object_kind,
       count(*) AS object_count
FROM pg_class c
JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
  AND c.relkind IN ('r','p','v','m','S','f')
GROUP BY 1,2 ORDER BY 1,2;

\echo '--- 4. Application relation owners ---'
SELECT n.nspname AS schema_name, c.relname AS object_name,
       c.relkind AS object_kind, pg_get_userbyid(c.relowner) AS owner
FROM pg_class c
JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname IN ('public','private')
  AND c.relkind IN ('r','p','v','m','S','f')
ORDER BY 1,2;

\echo '--- 5. RLS flags ---'
SELECT n.nspname AS schema_name, c.relname AS table_name,
       c.relrowsecurity AS rls_enabled,
       c.relforcerowsecurity AS rls_forced,
       pg_get_userbyid(c.relowner) AS owner
FROM pg_class c
JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname IN ('public','private')
  AND c.relkind IN ('r','p')
ORDER BY 1,2;

\echo '--- 6. RLS policy definitions ---'
SELECT schemaname, tablename, policyname, permissive, roles,
       cmd, qual, with_check
FROM pg_policies
WHERE schemaname IN ('public','private')
ORDER BY schemaname, tablename, policyname;

\echo '--- 7. Security-definer functions and effective EXECUTE ACL entries ---'
SELECT n.nspname AS schema_name, p.proname AS function_name,
       pg_get_function_identity_arguments(p.oid) AS identity_arguments,
       pg_get_userbyid(p.proowner) AS owner,
       p.proconfig AS function_settings,
       CASE WHEN x.grantee = 0 THEN 'PUBLIC'
            ELSE pg_get_userbyid(x.grantee) END AS grantee,
       x.privilege_type, x.is_grantable
FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
CROSS JOIN LATERAL aclexplode(
  COALESCE(p.proacl, acldefault('f'::"char", p.proowner))
) AS x
WHERE n.nspname IN ('public','private')
  AND p.prosecdef
  AND x.privilege_type='EXECUTE'
ORDER BY 1,2,3,6;

\echo '--- 8. Schema ACL entries ---'
SELECT n.nspname AS schema_name,
       CASE WHEN x.grantee=0 THEN 'PUBLIC'
            ELSE pg_get_userbyid(x.grantee) END AS grantee,
       x.privilege_type, x.is_grantable
FROM pg_namespace n
CROSS JOIN LATERAL aclexplode(
  COALESCE(n.nspacl, acldefault('n'::"char", n.nspowner))
) AS x
WHERE n.nspname IN ('public','private','extensions','storage','auth')
ORDER BY 1,2,3;

\echo '--- 9. Default privileges ---'
SELECT n.nspname AS schema_name,
       pg_get_userbyid(d.defaclrole) AS grantor_role,
       CASE WHEN x.grantee=0 THEN 'PUBLIC'
            ELSE pg_get_userbyid(x.grantee) END AS grantee,
       d.defaclobjtype AS object_type,
       x.privilege_type, x.is_grantable
FROM pg_default_acl d
LEFT JOIN pg_namespace n ON n.oid=d.defaclnamespace
CROSS JOIN LATERAL aclexplode(d.defaclacl) AS x
WHERE n.nspname IN ('public','private') OR d.defaclnamespace=0
ORDER BY 1,2,3,4,5;

\echo '--- 10. Trigger inventory (application schemas) ---'
SELECT n.nspname AS schema_name, c.relname AS table_name,
       t.tgname AS trigger_name, pg_get_triggerdef(t.oid, true) AS definition
FROM pg_trigger t
JOIN pg_class c ON c.oid=t.tgrelid
JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE NOT t.tgisinternal AND n.nspname IN ('public','private')
ORDER BY 1,2,3;

 
\echo '--- 11. Relation ACL entries (tables, views and sequences) ---'
SELECT n.nspname AS schema_name, c.relname AS object_name,
       CASE WHEN x.grantee=0 THEN 'PUBLIC'
            ELSE pg_get_userbyid(x.grantee) END AS grantee,
       x.privilege_type, x.is_grantable
FROM pg_class c
JOIN pg_namespace n ON n.oid=c.relnamespace
CROSS JOIN LATERAL aclexplode(
  COALESCE(c.relacl, acldefault(
    (CASE WHEN c.relkind='S' THEN 'S' ELSE 'r' END)::"char",
    c.relowner
  ))
) AS x
WHERE n.nspname IN ('public','private')
  AND c.relkind IN ('r','p','v','m','S','f')
ORDER BY 1,2,3,4;

\echo '--- 12. Column-level ACL entries ---'
SELECT n.nspname AS schema_name, c.relname AS table_name,
       a.attname AS column_name,
       CASE WHEN x.grantee=0 THEN 'PUBLIC'
            ELSE pg_get_userbyid(x.grantee) END AS grantee,
       x.privilege_type, x.is_grantable
FROM pg_attribute a
JOIN pg_class c ON c.oid=a.attrelid
JOIN pg_namespace n ON n.oid=c.relnamespace
CROSS JOIN LATERAL aclexplode(
  COALESCE(a.attacl, '{}'::aclitem[])
) AS x
WHERE n.nspname IN ('public','private')
  AND c.relkind IN ('r','p','v','m')
  AND a.attnum > 0
  AND NOT a.attisdropped
ORDER BY 1,2,3,4,5;

\echo '--- 13. Database role memberships (names and grant flags only) ---'
SELECT pg_get_userbyid(m.member) AS member_role,
       pg_get_userbyid(m.roleid) AS granted_role,
       pg_get_userbyid(m.grantor) AS grantor_role,
       m.admin_option
FROM pg_auth_members m
ORDER BY 1,2;

\echo '=== END OF INVENTORY ==='
