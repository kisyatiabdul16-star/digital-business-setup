import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213220000_whatsapp_business_insights_snapshot.sql", import.meta.url), "utf8");
assert.match(migration, /whatsapp_business_insights_snapshot/);
assert.match(migration, /p_period_days NOT BETWEEN 1 AND 90/);
assert.match(migration, /verified_paid_total/);
assert.match(migration, /top_products_by_verified_paid_orders/);
assert.match(migration, /low_stock_products/);
assert.match(migration, /delayed_deliveries/);
assert.match(migration, /customer_credit_outstanding_by_shop_currency/);
assert.match(migration, /payment_status='paid'/);
assert.match(migration, /SECURITY DEFINER/);
assert.match(migration, /SET search_path = ''/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_business_insights_snapshot\(uuid,integer\) FROM PUBLIC,anon,authenticated/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_business_insights_snapshot\(uuid,integer\) TO service_role/);
assert.doesNotMatch(migration, /UPDATE public\.orders|UPDATE private\.inventory_balances|INSERT INTO private\.inventory_movements|DELETE FROM/);
console.log("KhanWHSP business insights snapshot checks passed.");
