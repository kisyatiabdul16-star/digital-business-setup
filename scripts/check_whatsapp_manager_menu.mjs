import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");

// WhatsApp's interactive manager menu contract (Meta list messages allow at most 10 rows).
assert.match(source, /async function sendManagerMenu\(recipient: string, language: "sw" \| "en" = "sw"\)/);
assert.match(source, /type: "interactive"/);
assert.match(source, /type: "list"/);
assert.match(source, /button: en \? "Open menu" : "Fungua menyu"/);

const ids = [...source.matchAll(/id: "(KM_[A-Z_]+)"/g)].map((match) => match[1]);
assert.equal(ids.length, 10, "The manager list should contain exactly ten actions.");
assert.equal(new Set(ids).size, ids.length, "Manager menu row IDs must be unique.");
for (const required of [
  "KM_SUMMARY", "KM_PRODUCTS", "KM_ORDERS", "KM_STOCK", "KM_ADD_PRODUCT",
  "KM_CHANGE_PRICE", "KM_DELIVERY", "KM_STAFF", "KM_PURCHASES", "KM_MORE",
]) {
  assert.ok(ids.includes(required), `Missing manager menu action: ${required}`);
}

// Language preferences are stored independently for managers and customers.
assert.match(source, /whatsapp_get_manager_language/);
assert.match(source, /whatsapp_set_manager_language/);
assert.match(source, /whatsapp_get_customer_language/);
assert.match(source, /whatsapp_set_customer_language/);
assert.match(source, /KM_LANG_SW/);
assert.match(source, /KM_LANG_EN/);

// Order and payment transitions require server-side confirmation and verified payment.
assert.match(source, /whatsapp_manager_prepare_order_status/);
assert.match(source, /whatsapp_manager_confirm_order_status/);
assert.match(source, /whatsapp_record_order_cash_collection/);
assert.match(source, /whatsapp_manager_prepare_fulfillment/);
assert.match(source, /whatsapp_manager_confirm_fulfillment/);
assert.ok(source.includes("whatsapp_manager_confirm_order_status"), "Order completion must use the guarded server-side confirmation RPC.");

// Webhook authenticity, replay protection, and request throttling.
assert.match(source, /x-hub-signature-256/);
assert.match(source, /whatsapp_record_webhook_event/);
assert.match(source, /whatsapp_sender_rate_limits|rate_limit/);

// English manager command aliases and safe response localization.
assert.ok(source.includes("/^ADD\\\\s+PRODUCT\\\\s+/i"), "ADD PRODUCT alias must match whitespace.");
assert.ok(source.includes("/^(?:CHANGE\\\\s+PRICE|PRICE)\\\\s+/i"), "CHANGE PRICE alias must match whitespace.");
assert.ok(source.includes("/^CONFIRM\\\\s+ORDER\\\\s+/i"), "CONFIRM ORDER alias must match whitespace.");
assert.ok(source.includes("/^COMPLETE\\\\s+ORDER\\\\s+/i"), "COMPLETE ORDER alias must match whitespace.");
assert.ok(source.includes("/^CANCEL\\\\s+ORDER\\\\s+/i"), "CANCEL ORDER alias must match whitespace.");
assert.match(source, /whole line labels\/headings/);
assert.match(source, /line\.startsWith\(sw\)/);

console.log("WhatsApp manager menu, language, order, payment and security contract checks passed.");
