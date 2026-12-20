import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261219160000_scope_whatsapp_staff_reads_to_assigned_locations.sql", import.meta.url), "utf8");
const orders = migration.slice(migration.indexOf("CREATE OR REPLACE FUNCTION public.whatsapp_manager_orders"));
const products = migration.slice(migration.indexOf("CREATE OR REPLACE FUNCTION public.whatsapp_manager_products"));
const summary = migration.slice(migration.indexOf("CREATE OR REPLACE FUNCTION public.whatsapp_manager_summary"));

for (const [name, source] of [["orders",orders],["products",products],["summary",summary]]) {
  assert.match(source, /whatsapp_manager_context\(p_sender_hash\)/, name+" must resolve an active linked operator");
  assert.match(source, /v_role IN \('owner','manager'\)/, name+" must preserve owner/manager shop-wide access");
  assert.match(source, /v_role = 'staff'/, name+" must validate staff access");
  assert.match(source, /whatsapp_operator_location_access/, name+" must enforce assigned branch locations");
  assert.match(source, /inventory_locations/, name+" must exclude inactive branches");
}
assert.match(orders, /m\.reference_type = 'order'/);
assert.match(orders, /m\.reference_id = o\.id/);
assert.ok(orders.includes("WHEN v_role IN ('owner','manager') THEN o.total_amount") && orders.includes("ELSE NULL") && orders.includes("END AS total_amount"), "Staff totals stay hidden without location-level valuation.");
assert.match(products, /inventory_balances/);
assert.match(products, /inventory_variant_balances/);
assert.match(summary, /inventory_balances/);
assert.match(summary, /inventory_variant_balances/);
assert.match(products, /inventory_variant_balances/);
assert.match(summary, /'orders_total'/);
assert.match(summary, /'orders_pending'/);
assert.match(summary, /'orders_today'/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_manager_orders\(text\)/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_manager_products\(text\)/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_manager_summary\(text\)/);
console.log("WhatsApp staff read scopes are limited to assigned active branches; owner/manager shop-wide access is preserved.");
