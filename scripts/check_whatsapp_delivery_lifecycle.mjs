import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const fulfillmentMigration = await readFile(new URL("../supabase/migrations/20261213163836_whatsapp_delivery_fulfillment_engine.sql", import.meta.url), "utf8");
const courierMigration = await readFile(new URL("../supabase/migrations/20261213164918_whatsapp_courier_network_engine.sql", import.meta.url), "utf8");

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

// Database authorization and courier isolation must hold even when the
// webhook is bypassed and the service-role RPC is called directly.
assert.ok(fulfillmentMigration.includes("public.whatsapp_manager_context(p_sender_hash)"));
assert.ok(fulfillmentMigration.includes("v_role not in ('owner','manager')"));
assert.ok(fulfillmentMigration.includes("v_role not in ('owner','manager') then raise exception 'Permission denied'"));
assert.ok(fulfillmentMigration.includes("where s.sender_hash=p_sender_hash and s.confirmation_hash=p_confirmation_hash"));
assert.ok(fulfillmentMigration.includes("v_current_status is distinct from v_old_status"));
assert.ok(courierMigration.includes("where f.courier_sender_hash=p_sender_hash"));
assert.ok(courierMigration.includes("if not exists(select 1 from private.whatsapp_courier_profiles p where p.sender_hash=p_sender_hash and p.active=true)"));
assert.ok(courierMigration.includes("v_f.delivery_status='assigned' and p_new_status='picked_up' and v_f.courier_accepted_at is not null"));
assert.ok(courierMigration.includes("v_f.delivery_status='picked_up' and p_new_status='in_transit'"));
assert.ok(courierMigration.includes("v_f.delivery_status='in_transit' and p_new_status='delivered'"));
assert.ok(courierMigration.includes("Courier must register on this WhatsApp number before assignment"));
console.log("KhanWHSP WhatsApp delivery and customer tracking contract checks passed.");
