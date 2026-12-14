import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const webhook = await readFile(
  new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url),
  "utf8"
);

assert.match(webhook, /whatsapp_manager_prepare_fulfillment_v2/);
assert.match(webhook, /Courier lazima ajisajili kwanza/);
assert.match(webhook, /whatsapp_customer_delivery_tracking/);
assert.match(webhook, /p_customer_phone:\s*String\(message\.from\)/);
assert.match(webhook, /whatsapp_courier_accept_job/);
assert.match(webhook, /whatsapp_courier_update_status/);

const manager = webhook.slice(
  webhook.indexOf("const deliveryMatch ="),
  webhook.indexOf("if (/^(ODA|ODA ZANGU|ORDERS)$/i.test(message))")
);
assert.match(manager, /randomNumericCode\(8\)/);
assert.match(manager, /THIBITISHA /);
assert.match(manager, /GHAIRI /);

console.log("KhanWHSP WhatsApp delivery and customer tracking contract checks passed.");
