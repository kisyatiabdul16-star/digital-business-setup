import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(
  new URL("../supabase/migrations/20261214250000_whatsapp_full_refund_ledger_and_callback_validation.sql", import.meta.url),
  "utf8"
);

assert.match(migration, /CREATE TABLE private\.order_payment_refunds/);
assert.match(migration, /UNIQUE \(provider, provider_refund_id\)/);
assert.match(migration, /UNIQUE \(payment_intent_id\)/);
assert.match(migration, /p_result='refunded'/);
assert.match(migration, /v_intent\.status<>'verified' OR v_order\.payment_status<>'paid'/);
assert.match(migration, /p_amount IS DISTINCT FROM v_intent\.amount/);
assert.match(migration, /p_currency IS DISTINCT FROM v_intent\.currency/);
assert.match(migration, /refund_replay_mismatch/);
assert.match(migration, /provider_refund_reference_already_used/);
assert.match(migration, /'refunded','provider',p_provider_transaction_id/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_record_order_payment_result/);
assert.match(migration, /TO service_role/);

console.log("KhanWHSP full refund ledger and callback validation contract checks passed.");
