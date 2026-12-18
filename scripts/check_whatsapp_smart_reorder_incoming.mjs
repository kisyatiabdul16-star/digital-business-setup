import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261214084500_whatsapp_smart_reorder_incoming_purchase_orders.sql", import.meta.url), "utf8");
const paymentFree = await readFile(new URL("../supabase/migrations/20261218131248_remove_payment_dependencies_from_order_analytics_and_cogs.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");

assert.match(migration, /whatsapp_smart_reorder_snapshot/);
assert.match(paymentFree, /whatsapp_smart_reorder_snapshot/);
assert.match(paymentFree, /o\\.status='completed'/);
assert.doesNotMatch(paymentFree, /payment_status/);
assert.match(migration, /whatsapp_purchase_order_items/);
assert.match(migration, /whatsapp_purchase_orders/);
assert.match(migration, /po\.status IN \('submitted','partially_received'\)/);
assert.match(migration, /quantity_ordered-poi\.quantity_received/);
assert.match(migration, /available\(\)\s*\+incoming_units|available\+incoming_units/i);
assert.match(migration, /suggested_reorder_units/);
assert.match(migration, /SECURITY DEFINER/);
assert.match(migration, /SET search_path = ''/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_smart_reorder_snapshot\(uuid,integer,integer\) FROM PUBLIC,anon,authenticated/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_smart_reorder_snapshot\(uuid,integer,integer\) TO service_role/);
assert.doesNotMatch(migration, /UPDATE private\.inventory_balances|INSERT INTO private\.inventory_movements|INSERT INTO private\.whatsapp_purchase_orders|DELETE FROM/);
assert.match(webhook, /admin\.rpc\("whatsapp_smart_reorder_snapshot"/);
assert.match(webhook, /REORDER — makadirio ya stock ya kuagiza tena/);
console.log("KhanWHSP incoming-purchase-aware smart reorder checks passed.");
