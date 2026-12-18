import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213210000_whatsapp_order_exception_queue.sql", import.meta.url), "utf8");
const audit = await readFile(new URL("../supabase/migrations/20261213213000_whatsapp_order_exception_audit_context.sql", import.meta.url), "utf8");
const paymentFree = await readFile(new URL("../supabase/migrations/20261218131248_remove_payment_dependencies_from_order_analytics_and_cogs.sql", import.meta.url), "utf8");
assert.match(migration, /whatsapp_order_exception_queue/);
for (const kind of ["delivery_failed", "delivery_returned", "stale_open_order", "confirmed_order_missing_delivery_location", "expired_delivery_location_session"]) assert.match(migration, new RegExp(kind));
for (const sql of [migration, audit]) {
  assert.match(sql, /SECURITY DEFINER/);
  assert.match(sql, /SET search_path = ''/);
  assert.match(sql, /REVOKE ALL ON FUNCTION public\.whatsapp_order_exception_queue\(uuid\) FROM PUBLIC,anon,authenticated/);
  assert.match(sql, /GRANT EXECUTE ON FUNCTION public\.whatsapp_order_exception_queue\(uuid\) TO service_role/);
  assert.doesNotMatch(sql, /UPDATE public\.orders|UPDATE private\.inventory_balances|INSERT INTO private\.inventory_movements|DELETE FROM/);
}
assert.match(audit, /whatsapp_fulfillment_events/);
assert.match(audit, /whatsapp_command_audit/);
assert.match(audit, /recent_fulfillment_events/);
assert.match(audit, /last_manager_action_at/);
assert.match(audit, /review_failure_then_reassign_registered_courier_with_confirmation/);
assert.match(paymentFree,/whatsapp_order_exception_queue/);
assert.doesNotMatch(paymentFree,/completed_unpaid_orders|completed_order_unpaid|payment_status|payment_method|verify_actual_cash_receipt/);
console.log("KhanWHSP order exception + audit context checks passed.");
