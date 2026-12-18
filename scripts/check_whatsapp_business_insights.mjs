import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261218131248_remove_payment_dependencies_from_order_analytics_and_cogs.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
assert.match(migration,/whatsapp_business_insights_snapshot/);
assert.match(migration,/fulfilled_sales_value/);
assert.match(migration,/top_products_by_completed_orders/);
assert.match(migration,/WHERE o\.status='completed'/);
assert.doesNotMatch(migration,/payment_status|verified_paid_total|unpaid_total|payment_method/);
assert.match(migration,/low_stock_products/);
assert.match(migration,/delayed_deliveries/);
assert.match(migration,/SECURITY DEFINER/);
assert.match(migration,/SET search_path TO ''/);
assert.match(webhook,/admin\.rpc\("whatsapp_business_insights_snapshot"/);
assert.match(webhook,/AKILI YA BIASHARA · SIKU 7/);
assert.match(webhook,/top_products_by_completed_orders/);
assert.doesNotMatch(webhook,/verified_paid_total|unpaid_total|payment_status/);
console.log("Khan Digital completed-order business insights checks passed.");
