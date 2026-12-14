import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");

assert.match(source, /async function sendManagerMenu\(recipient: string\)/);
assert.match(source, /type: "list"/);
assert.match(source, /button: "Fungua menyu"/);
assert.match(source, /message\.interactive\?\.list_reply\?\.id/);
assert.match(source, /managerRows\[0\]\?\.shop_id/);
assert.match(source, /await sendManagerMenu\(sender\)/);
assert.match(source, /whatsapp_manager_prepare_add_product/);
assert.match(source, /whatsapp_manager_prepare_update_price/);
assert.match(source, /whatsapp_manager_prepare_order_status/);
assert.match(source, /whatsapp_inventory_set_stock/);
assert.match(source, /whatsapp_inventory_adjust_stock/);
assert.match(source, /whatsapp_inventory_products/);
assert.match(source, /whatsapp_customer_credit_add/);
assert.match(source, /whatsapp_customer_credit_cash_payment/);
assert.match(source, /whatsapp_customer_credit_summary/);
assert.match(source, /x-hub-signature-256/);
assert.match(source, /whatsapp_record_webhook_event/);

const ids = [...source.matchAll(/id: "(KM_[A-Z_]+)"/g)].map((match) => match[1]);
assert.equal(ids.length, 10, "The manager list should contain exactly ten actions.");
assert.equal(new Set(ids).size, ids.length, "Manager menu row IDs must be unique.");
for (const required of [
  "KM_SUMMARY", "KM_PRODUCTS", "KM_ORDERS", "KM_STOCK", "KM_ADD_PRODUCT",
  "KM_CHANGE_PRICE", "KM_DELIVERY", "KM_STAFF", "KM_PURCHASES", "KM_MORE",
]) {
  assert.ok(ids.includes(required), `Missing manager menu action: ${required}`);
}

// Order status commands are intentionally available inside the Orders service,
// rather than consuming extra rows in WhatsApp's ten-row interactive menu.
for (const action of ["KM_CONFIRM_ORDER", "KM_COMPLETE_ORDER", "KM_CANCEL_ORDER"]) {
  assert.ok(source.includes(action + ':"Tuma:'), `Missing order status command prompt: ${action}`);
}
assert.match(source, /whatsapp_manager_prepare_order_status/);

console.log("WhatsApp manager menu contract checks passed.");
