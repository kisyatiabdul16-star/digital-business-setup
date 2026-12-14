import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const page = await readFile(new URL("../platform-admin.html", import.meta.url), "utf8");
const api = await readFile(new URL("../supabase/functions/platform-admin/index.ts", import.meta.url), "utf8");
const migration = await readFile(new URL("../supabase/migrations/20261214105918_platform_admin_user_usage_metrics.sql", import.meta.url), "utf8");
const whatsappMigration = await readFile(new URL("../supabase/migrations/20261214112702_platform_admin_whatsapp_customer_activity_scope_fix.sql", import.meta.url), "utf8");

for (const id of [
  "mRegisteredUsers", "mActiveUsers", "mMerchantUsers", "mOrderCustomers",
  "mWhatsappCustomers", "mWhatsappActive", "mPaymentIntents", "mPaymentIntentsPending",
]) assert.ok(page.includes(id), `Admin UI is missing metric ${id}`);

for (const field of [
  "registeredAccounts", "accountsActiveLast30Days", "merchantAccounts",
  "customersWithOrders", "whatsappCustomerProfiles", "whatsappCustomersActiveLast30Days", "paymentIntentsTotal",
  "paymentIntentsPending",
]) assert.ok(api.includes(field), `Admin API is missing aggregate ${field}`);

assert.match(api, /server\.auth\.getUser\(bearer\)/);
assert.match(api, /platform_admin_lookup/);
assert.match(api, /writeAudit/);
assert.match(api, /adminRecord\.status !== "active"/);
assert.match(api, /adminRecord\.approved_at/);

assert.match(migration, /FROM auth\.users/);
assert.match(whatsappMigration, /deleted_at IS NULL/);
assert.match(migration, /coalesce\(is_anonymous, false\) = false/);
assert.match(migration, /last_sign_in_at >= now\(\) - interval '30 days'/);
assert.match(migration, /FROM private\.order_payment_intents/);
assert.match(whatsappMigration, /FROM private\.whatsapp_webhook_events/);
assert.match(whatsappMigration, /phone_number_id IS NOT NULL/);
assert.match(whatsappMigration, /received_at >= now\(\) - interval '30 days'/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.platform_admin_overview_snapshot\(\) FROM PUBLIC, anon, authenticated/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.platform_admin_overview_snapshot\(\) TO service_role/);

assert.match(page, /noindex,nofollow/);
assert.match(page, /hakuna namba au majina binafsi yanayoonyeshwa/i);
console.log("Platform admin user and payment aggregate metrics checks passed.");
