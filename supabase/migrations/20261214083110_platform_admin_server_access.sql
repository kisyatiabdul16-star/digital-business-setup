grant select on private.platform_admins to service_role;
grant insert on private.platform_admin_audit to service_role;
revoke all on private.platform_admins from anon, authenticated;
revoke all on private.platform_admin_audit from anon, authenticated;

