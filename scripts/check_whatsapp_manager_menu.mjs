import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const has = (fragment, message = fragment) => assert.ok(source.includes(fragment), `Missing WhatsApp contract: ${message}`);

// WhatsApp's interactive manager menu contract (Meta list messages allow at most 10 rows).
has('async function sendManagerMenu(recipient: string, language: "sw" | "en" = "sw")');
has('type: "interactive"');
has('type: "list"');
has('button: en ? "Open menu" : "Fungua menyu"');

const ids = [...source.matchAll(/id: "(KM_[A-Z_]+)"/g)].map((match) => match[1]);
assert.equal(ids.length, 10, "The manager list should contain exactly ten actions.");
assert.equal(new Set(ids).size, ids.length, "Manager menu row IDs must be unique.");
for (const required of [
  "KM_SUMMARY", "KM_PRODUCTS", "KM_ORDERS", "KM_STOCK", "KM_ADD_PRODUCT",
  "KM_CHANGE_PRICE", "KM_DELIVERY", "KM_STAFF", "KM_PURCHASES", "KM_MORE",
]) assert.ok(ids.includes(required), `Missing manager menu action: ${required}`);

// Language preferences are stored independently for managers and customers.
for (const item of [
  "whatsapp_get_manager_language", "whatsapp_set_manager_language",
  "whatsapp_get_customer_language", "whatsapp_set_customer_language",
  "KM_LANG_SW", "KM_LANG_EN",
]) has(item);

// Order, payment, and delivery changes use server-side confirmation RPCs.
for (const item of [
  "whatsapp_manager_prepare_order_status", "whatsapp_manager_confirm_order_status",
  "whatsapp_record_order_cash_collection", "whatsapp_manager_prepare_fulfillment",
  "whatsapp_manager_confirm_fulfillment",
]) has(item);

// Webhook authenticity, replay protection, and request throttling.
for (const item of [
  "x-hub-signature-256", "whatsapp_record_webhook_event", "whatsapp_consume_sender_limit",
]) has(item);

// English manager command prefixes must match real whitespace, not a literal backslash.
for (const item of [
  "/^ADD\\s+PRODUCT\\s+/i",
  "/^(?:CHANGE\\s+PRICE|PRICE)\\s+/i",
  "/^CONFIRM\\s+ORDER\\s+/i",
  "/^COMPLETE\\s+ORDER\\s+/i",
  "/^CANCEL\\s+ORDER\\s+/i",
]) has(item, `working English command prefix ${item}`);

// English localization must not rewrite merchant-entered product/shop names.
has("whole line labels/headings");
has("line.startsWith(sw)");

console.log("WhatsApp manager menu, language, order, payment and security contract checks passed.");
