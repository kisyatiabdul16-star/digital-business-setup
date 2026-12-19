import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const has = (fragment, message = fragment) => assert.ok(source.includes(fragment), `Missing WhatsApp contract: ${message}`);

function functionBlock(startMarker, endMarker) {
  const start = source.indexOf(startMarker);
  assert.ok(start >= 0, `Missing function: ${startMarker}`);
  const end = source.indexOf(endMarker, start + startMarker.length);
  assert.ok(end > start, `Could not find end marker for: ${startMarker}`);
  return source.slice(start, end);
}

function assertBilingualTenRowMenu(block, requiredIds, label) {
  const ids = [...block.matchAll(/id: "(KM_[A-Z_]+)"/g)].map(match => match[1]);
  const uniqueIds = [...new Set(ids)];
  assert.equal(uniqueIds.length, 10, `${label} must contain exactly ten unique actions.`);
  assert.equal(ids.length, 20, `${label} must define the same ten action IDs in both languages.`);
  for (const required of requiredIds) {
    assert.ok(uniqueIds.includes(required), `${label} is missing action: ${required}`);
  }
}

const mainMenu = functionBlock(
  "async function sendShopManagerMenu(",
  "async function sendShopManagerMoreMenu("
);
const moreMenu = functionBlock(
  "async function sendShopManagerMoreMenu(",
  "async function sendShopLocationRequest("
);

// WhatsApp interactive list messages have a maximum of ten rows per list.
for (const item of [
  'type: "interactive"',
  'type: "list"',
  'button: en ? "Open menu" : "Fungua menyu"',
]) has(item);

assertBilingualTenRowMenu(mainMenu, [
  "KM_SUMMARY", "KM_PRODUCTS", "KM_ORDERS", "KM_STOCK", "KM_ADD_PRODUCT",
  "KM_CHANGE_PRICE", "KM_DELIVERY", "KM_STAFF", "KM_PURCHASES", "KM_MORE",
], "Main manager menu");

assertBilingualTenRowMenu(moreMenu, [
  "KM_CATEGORIES", "KM_REORDER", "KM_COSTS", "KM_REPORTS", "KM_INTELLIGENCE",
  "KM_SUPPLIERS", "KM_CLAIMS", "KM_TRANSFERS", "KM_CAMPAIGNS", "KM_PROFILE",
], "Advanced manager menu");

// Every advanced menu action must route to a real canonical command.
for (const item of [
  'KM_CATEGORIES: "MAKUNDI"',
  'KM_REORDER: "REORDER"',
  'KM_COSTS: "GHARAMA"',
  'KM_REPORTS: "RIPOTI"',
  'KM_INTELLIGENCE: "INTEL"',
  'KM_SUPPLIERS: "SUPPLIERS"',
  'KM_CLAIMS: "CLAIMS"',
  'KM_TRANSFERS: "OMBI UGAVI"',
  'KM_CAMPAIGNS: "KAMPENI"',
  'KM_PROFILE: "DUKA"',
]) has(item, `advanced menu route ${item}`);
has('selectedId === "KM_MORE"');
has("WHSP YAKO NDIO DUKA LAKO");
has("YOUR WHSP IS YOUR STORE");
has("connectedManagerPrompts[selectedId]");

// Language preferences are stored independently for managers and customers.
for (const item of [
  "whatsapp_get_manager_language", "whatsapp_set_manager_language",
  "whatsapp_get_customer_language", "whatsapp_set_customer_language",
  "KM_LANG_SW", "KM_LANG_EN",
]) has(item);

// Partial fulfillment visibility is available inside the WhatsApp manager command flow.
for (const item of [
  "whatsapp_manager_fulfillment_progress",
  "whatsapp_manager_prepare_partial_dispatch",
  "whatsapp_manager_confirm_partial_dispatch",
  "partialDispatchMatch",
  "TUMA ODA rejea | namba ya bidhaa | kiasi",
  "THIBITISHA UTUMAJI WA BIDHAA",
  "UTIMIZAJI ODA rejea",
  "fulfillmentProgressMatch",
  "quantity_dispatched",
  "quantity_damaged",
  "quantity_lost",
  "quantity_remaining",
]) has(item, "WhatsApp partial fulfillment progress " + item);

// Order and delivery changes use server-side confirmation RPCs.
for (const item of [
  "whatsapp_manager_prepare_order_status", "whatsapp_manager_confirm_order_status",
  "whatsapp_manager_prepare_fulfillment",
  "whatsapp_manager_confirm_fulfillment",
]) has(item);

// Tenant isolation and business-number token binding.
has("String(connectedNumberManager.shop_id) === String(connection.shop_id)");
has("connection.token");
has("whatsapp_manager_context");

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
]) has(item, "working English command prefix " + item);

// English localization must not rewrite merchant-entered product/shop names.
has("whole line labels/headings");
has("line.startsWith(sw)");

for (const removed of ["whatsapp_create_order_payment_intent","whatsapp_record_order_cash_collection","whatsapp_customer_credit_cash_payment","KHAN_PAY_COD_","POKEA TASLIMU","DENI LIPA","payment_status"]) assert.ok(!source.includes(removed), "Customer sale payment path remains: " + removed);
// Customer credit/debt ledgers are intentionally not part of Khan Digital.
for (const removed of [
  "KM_DEBTS", "KHAN_MY_CREDIT", "whatsapp_customer_credit_statement",
  "whatsapp_customer_credit_add", "whatsapp_customer_credit_summary",
  "DENI LANGU", "DENI ONGEZA",
]) assert.ok(!source.includes(removed), "Customer debt workflow remains exposed: " + removed);
console.log("WhatsApp manager menus, routing, language, payment-free order, customer-debt exclusion and security contract checks passed.");
