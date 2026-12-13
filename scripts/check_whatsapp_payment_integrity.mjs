import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213172744_whatsapp_payment_callback_integrity.sql", import.meta.url), "utf8");
const foundation = await readFile(new URL("../supabase/migrations/20261213153156_whatsapp_order_payment_lifecycle_foundation.sql", import.meta.url), "utf8");
const docs = await readFile(new URL("../docs/KHANWHSP-MASTER-STATUS.md", import.meta.url), "utf8");

for (const token of [
  "order_payment_provider_transaction_unique_idx",
  "provider_callback_rejected",
  "provider_not_eligible_for_automated_verification",
  "another_payment_already_verified_for_order",
  "order_not_payable",
  "verified_intent_replayed_with_different_transaction",
  "REVOKE ALL ON FUNCTION public.whatsapp_record_order_payment_result",
  "GRANT EXECUTE ON FUNCTION public.whatsapp_record_order_payment_result",
]) {
  assert.ok(migration.includes(token), `Payment integrity migration missing: ${token}`);
}

assert.match(migration, /v_intent\.provider\s*<>\s*'azampay'/);
assert.match(migration, /v_order\.status\s+NOT IN\s*\('pending','confirmed'\)/);
assert.match(migration, /v_intent\.provider_transaction_id\s*=\s*p_provider_transaction_id/);
assert.match(foundation, /UNIQUE\(order_id,request_id\)/);
assert.match(foundation, /p_amount\s+numeric/);
assert.ok(docs.includes("Payment integrity QA passed"), "Payment integrity QA is not documented");
assert.ok(docs.includes("run #336 passed"), "Latest payment CI run is not documented");
assert.ok(!docs.includes("manual/COD auto-verification"), "Documentation must not imply manual/COD can be auto-verified");

console.log("WhatsApp payment integrity contract checks passed.");
