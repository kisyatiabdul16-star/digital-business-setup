import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(
  new URL("../supabase/migrations/20261214200000_whatsapp_cod_cash_collection_and_completion_guard.sql", import.meta.url),
  "utf8"
);
const webhook = await readFile(
  new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url),
  "utf8"
);

assert.match(migration, /whatsapp_record_order_cash_collection/);
assert.match(migration, /v_role NOT IN \('owner','manager'\)/);
assert.match(migration, /FOR UPDATE/);
assert.match(migration, /p_amount IS DISTINCT FROM v_order\.total_amount/);
assert.match(migration, /checkout_payment_preference IS DISTINCT FROM 'cash_on_delivery'/);
assert.match(migration, /'cash_collected','merchant'/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_record_order_cash_collection[\s\S]*TO service_role/);
assert.match(migration, /seller_update_order_status[\s\S]*Order payment must be confirmed before completion/);
assert.match(migration, /whatsapp_manager_prepare_order_status[\s\S]*Order payment must be confirmed before completion/);
assert.match(migration, /whatsapp_manager_confirm_order_status[\s\S]*payment_not_confirmed/);

assert.match(webhook, /POKEA TASLIMU oda-ref \| kiasi \| maelezo/);
assert.match(webhook, /whatsapp_record_order_cash_collection/);
assert.match(webhook, /khan-whatsapp-cash-collection:/);
assert.match(webhook, /already yalirekodiwa/);
assert.match(webhook, /Si uthibitisho wa benki au Mobile Money/);

console.log("KhanWHSP COD cash collection and payment-gated completion contract checks passed.");
