import assert from "node:assert/strict";
import fs from "node:fs";

const migrationPath = "supabase/migrations/20261220180000_atomic_damaged_lost_fulfillment_exceptions.sql";
const migration = fs.readFileSync(migrationPath, "utf8");
const webhook = fs.readFileSync("supabase/functions/whatsapp-webhook/index.ts", "utf8");
const integration = fs.readFileSync("scripts/test_order_fulfillment_exception.sql", "utf8");
const concurrency = fs.readFileSync("scripts/test_order_fulfillment_exception_concurrency.mjs", "utf8");
const orders = fs.readFileSync("orders.html", "utf8");

const requiredMigrationPatterns = [
  [/CREATE OR REPLACE FUNCTION private\.assert_inventory_writeoff_cost_coverage/, "FIFO cost coverage preflight is required"],
  [/CREATE OR REPLACE FUNCTION private\.apply_order_fulfillment_exception/, "atomic exception core is required"],
  [/event_type,\s*quantity_dispatched,quantity_damaged,quantity_lost/, "exception event must retain damaged/lost quantities"],
  [/'delivery_exception'/, "delivery_exception event type is required"],
  [/'order_fulfillment_exception'/, "exception adjustment movement reference is required"],
  [/'release'/, "reservation release movement is required"],
  [/'adjustment_out'/, "writeoff adjustment movement is required"],
  [/SET CONSTRAINTS (?:private\\.)?inventory_cost_events_post_adjustment_writeoff_journal IMMEDIATE/, "writeoff journal must be forced and verified before success"],
  [/v_line_count <> 2/, "writeoff journal must contain balanced debit/credit lines"],
  [/p_actor_role IS NULL OR p_actor_role NOT IN \('owner','manager'\)/, "only owner/manager may apply exceptions"],
  [/SET search_path TO ''/, "security-definer functions must use an empty search_path"],
  [/REVOKE ALL ON FUNCTION private\.apply_order_fulfillment_exception[\s\S]*?FROM PUBLIC,anon,authenticated,service_role/, "private core must not be directly executable"],
  [/GRANT EXECUTE ON FUNCTION public\.seller_prepare_order_fulfillment_exception[\s\S]*?TO authenticated/, "seller prepare RPC must be authenticated-only"],
  [/GRANT EXECUTE ON FUNCTION public\.whatsapp_manager_prepare_delivery_exception[\s\S]*?TO service_role/, "WhatsApp prepare RPC must be service-role-only"],
];
for (const [pattern, message] of requiredMigrationPatterns) {
  assert.match(migration, pattern, message);
}

assert.ok(migration.includes("WHERE NOT (e.event_type = 'cost_writeoff' AND e.source_table IN ('inventory_movements','whatsapp_supplier_claim_returns'))"), "base FIFO valuation must exclude only writeoffs subtracted by the positions view");

const requiredWebhookPatterns = [
  [/TATIZO\s+ODA/, "WhatsApp damaged/lost command is missing"],
  [/whatsapp_manager_prepare_delivery_exception/, "WhatsApp prepare RPC call is missing"],
  [/whatsapp_manager_confirm_delivery_exception/, "WhatsApp confirm RPC call is missing"],
  [/THIBITISHA EXCEPTION YA DELIVERY/, "WhatsApp confirmation preview is missing"],
];
for (const [pattern, message] of requiredWebhookPatterns) {
  assert.match(webhook, pattern, message);
}

const requiredIntegrationPatterns = [
  [/Damaged-only/, "damaged-only regression test is missing"],
  [/Lost-only/, "lost-only regression test is missing"],
  [/Multi-location/, "multi-location regression test is missing"],
  [/Variant inventory path/, "variant regression test is missing"],
  [/FIFO split and sequential writeoffs/, "FIFO split/sequential writeoff test is missing"],
  [/Insufficient cost coverage/, "insufficient-cost rollback test is missing"],
  [/Mixed currencies/, "mixed-currency rejection test is missing"],
  [/Force a journal insert failure/, "journal-failure rollback test is missing"],
  [/seller_prepare_order_fulfillment_exception/, "authenticated seller wrapper test is missing"],
  [/whatsapp_manager_prepare_delivery_exception/, "WhatsApp manager wrapper test is missing"],
];
for (const [pattern, message] of requiredIntegrationPatterns) {
  assert.match(integration, pattern, message);
}


assert.match(migration, /quantity_dispatched\) FILTER\(WHERE e\.event_type='dispatch'\)/, "reconciliation must exclude exception units from good dispatches");
assert.match(migration, /exception_journal_mismatch/, "reconciliation must audit balanced exception journals");
assert.match(migration, /exception_valuation_mismatch/, "reconciliation must audit complete exception FIFO valuation");
assert.match(migration, /exception_qty/, "seller and WhatsApp progress must subtract exception quantities from remaining units");
assert.match(orders, /seller_prepare_order_fulfillment_exception/, "seller UI must prepare exception confirmation");
assert.match(orders, /seller_confirm_order_fulfillment_exception/, "seller UI must confirm exception writeoff");
assert.match(orders, /data-damaged/, "seller UI must collect damaged quantities");
assert.match(orders, /data-lost/, "seller UI must collect lost quantities");

assert.match(concurrency, /Promise\.all/, "concurrent confirmations must be exercised");
assert.match(concurrency, /exactly one concurrent exception may succeed/, "concurrency test must assert single-writer behavior");
assert.match(concurrency, /inventory_writeoff/, "concurrency test must verify journal creation");

console.log("Order fulfillment exception static security checks passed.");
