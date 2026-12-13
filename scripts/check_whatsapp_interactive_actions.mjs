import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const docs = await readFile(new URL("../docs/WHATSAPP-STORE-MANAGER.md", import.meta.url), "utf8");

// Customer quick replies must be decoded from both button and list replies.
assert.match(webhook, /message\.interactive\?\.button_reply\?\.id/);
assert.match(webhook, /message\.interactive\?\.list_reply\?\.id/);
assert.match(webhook, /message\.button\?\.payload/);

// Every customer-facing action offered in follow-up menus must have a route.
for (const action of ["KHAN_TRACK_ORDERS", "KHAN_MY_CREDIT", "KHAN_CATALOG", "KHAN_SHOP_HELP"]) {
  assert.ok(webhook.includes(action), `Missing WhatsApp customer action: ${action}`);
}
assert.match(webhook, /whatsapp_customer_delivery_tracking/);
assert.match(webhook, /whatsapp_customer_credit_statement/);
assert.match(webhook, /sendShopCatalog/);
assert.match(webhook, /KHAN_SHOP_HELP\|HELP\|MSAADA/);

// Merchant menu callbacks must be mapped to the same command handlers as typed commands.
for (const action of ["KM_SUMMARY", "KM_PRODUCTS", "KM_ORDERS", "KM_STOCK"]) {
  assert.ok(webhook.includes(action), `Missing merchant menu action: ${action}`);
}
assert.match(webhook, /managerCommands\[selectedId\]/);
assert.match(webhook, /sendManagerMenu/);

assert.ok(docs.includes("WhatsApp"), "Merchant WhatsApp operating guide missing");
console.log("WhatsApp interactive customer and merchant action contract checks passed.");
