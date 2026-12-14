import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(
  new URL("../supabase/migrations/20261214210000_include_completed_unpaid_in_exception_queue.sql", import.meta.url),
  "utf8"
);

assert.match(migration, /CREATE OR REPLACE FUNCTION public\.whatsapp_order_exception_queue/);
assert.match(migration, /completed_unpaid_orders AS/);
assert.match(migration, /o\.status='completed'\s+AND\s+o\.payment_status <> 'paid'/);
assert.match(migration, /'completed_order_unpaid'/);
assert.match(migration, /verify_actual_cash_receipt_or_provider_confirmation_before_manual_reconciliation/);
assert.match(migration, /never_assume_paid/);
assert.match(migration, /automation_policy[\s\S]*read_only_no_order_payment_inventory_or_delivery_state_changes/);
assert.doesNotMatch(migration, /\b(INSERT INTO|UPDATE public\.orders|DELETE FROM public\.orders)\b/i);

console.log("KhanWHSP completed-unpaid exception queue contract checks passed.");
