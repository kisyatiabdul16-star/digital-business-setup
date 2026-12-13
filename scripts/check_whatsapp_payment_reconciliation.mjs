import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213201500_whatsapp_payment_reconciliation_snapshot.sql", import.meta.url), "utf8");
assert.match(migration, /whatsapp_payment_reconciliation_snapshot/);
assert.match(migration, /stale_pending_intents_15m/);
assert.match(migration, /verified_intent_order_not_paid/);
assert.match(migration, /refunded_intent_order_not_refunded/);
assert.match(migration, /terminal_intent_order_paid/);
assert.match(migration, /azam_pay_paid_without_verified_intent/);
assert.match(migration, /provider_callback_rejected/);
assert.match(migration, /interval '15 minutes'/);
assert.match(migration, /interval '24 hours'/);
assert.match(migration, /SECURITY DEFINER/);
assert.match(migration, /SET search_path = ''/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_payment_reconciliation_snapshot\(uuid\) FROM PUBLIC,anon,authenticated/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_payment_reconciliation_snapshot\(uuid\) TO service_role/);
console.log("KhanWHSP payment reconciliation contract checks passed.");
