create policy public_order_rate_limits_deny_client_access
on private.public_order_rate_limits
for all
to anon, authenticated
using (false)
with check (false);
