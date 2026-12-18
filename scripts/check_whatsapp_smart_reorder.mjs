import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261218131248_remove_payment_dependencies_from_order_analytics_and_cogs.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
assert.match(migration,/whatsapp_smart_reorder_snapshot/);
assert.match(migration,/p_lookback_days NOT BETWEEN 7 AND 90/);
assert.match(migration,/p_target_cover_days NOT BETWEEN 3 AND 60/);
assert.match(migration,/o\.status='completed'/);
assert.match(migration,/completed_orders_in_period/);
assert.match(migration,/low_stock_threshold/);
assert.match(migration,/estimated_days_of_cover/);
assert.match(migration,/suggested_reorder_units/);
assert.match(migration,/SECURITY DEFINER/);
assert.match(migration,/SET search_path TO ''/);
assert.doesNotMatch(migration,/payment_status|paid_orders/);
assert.match(webhook,/admin\.rpc\("whatsapp_smart_reorder_snapshot"/);
assert.match(webhook,/REORDER — makadirio ya stock ya kuagiza tena/);
console.log("Khan Digital completed-order smart reorder checks passed.");
