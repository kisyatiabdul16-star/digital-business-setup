import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261219160000_scope_whatsapp_staff_reads_to_assigned_locations.sql", import.meta.url), "utf8");
const orders = migration.slice(
  migration.indexOf("CREATE OR REPLACE FUNCTION public.whatsapp_manager_orders"),
  migration.indexOf("CREATE OR REPLACE FUNCTION public.whatsapp_manager_products")
);
const products = migration.slice(
  migration.indexOf("CREATE OR REPLACE FUNCTION public.whatsapp_manager_products"),
  migration.indexOf("CREATE OR REPLACE FUNCTION public.whatsapp_manager_summary")
);
const summary = migration.slice(migration.indexOf("CREATE OR REPLACE FUNCTION public.whatsapp_manager_summary"));

const functions = [["orders", orders], ["products", products], ["summary", summary]];
for (const [name, source] of functions) {
  assert.ok(source.length > 0, name + " function must exist");
  assert.match(source, /LANGUAGE plpgsql[\\s\\S]*SECURITY DEFINER[\\s\\S]*SET search_path TO ''/, name + " must be SECURITY DEFINER with an empty search_path");
  assert.match(source, /whatsapp_manager_context\\(p_sender_hash\\)/, name + " must resolve the linked operator");
  assert.match(source, /v_role IN \\('owner','manager'\\)/, name + " must preserve owner/manager shop-wide access");
  assert.match(source, /v_role = 'staff'/, name + " must apply staff-specific restrictions");
  assert.match(source, /whatsapp_operator_location_access/, name + " must enforce assigned branch access");
  assert.match(source, /a\\.sender_hash = p_sender_hash/, name + " must bind access to the requesting WhatsApp identity");
  assert.match(source, /l\\.is_active = true/, name + " must exclude inactive branches");
  assert.match(source, /a\\.shop_id = v_shop_id/, name + " must keep branch assignments within the operator's shop");
}

assert.match(orders, /m\\.reference_type = 'order'/, "Order list must use order-linked inventory activity");
assert.match(orders, /m\\.reference_id = o\\.id/, "Order list must match the exact order id");
assert.match(orders, /m\\.location_id = a\\.location_id/, "Order list must match the assigned location");
assert.ok(
  orders.includes("WHEN v_role IN ('owner','manager') THEN o.total_amount") &&
  orders.includes("ELSE NULL") &&
  orders.includes("END AS total_amount"),
  "Staff monetary totals must remain hidden until branch-level valuation exists."
);

for (const [name, source] of [["products", products], ["summary", summary]]) {
  assert.match(source, /private\\.inventory_balances/, name + " must scope standard products to assigned-location balances");
  assert.match(source, /private\\.inventory_variant_balances/, name + " must scope variant products to assigned-location balances");
}
assert.match(summary, /'orders_total'/);
assert.match(summary, /'orders_pending'/);
assert.match(summary, /'orders_today'/);
assert.equal((summary.match(/m\\.reference_type = 'order'/g) ?? []).length, 3, "Every order summary counter must apply branch scoping.");
assert.equal((summary.match(/m\\.reference_id = o\\.id/g) ?? []).length, 3, "Every order summary counter must match the exact order id.");

for (const fn of ["whatsapp_manager_orders", "whatsapp_manager_products", "whatsapp_manager_summary"]) {
  assert.ok(migration.includes(`REVOKE ALL ON FUNCTION public.${fn}(text) FROM PUBLIC, anon, authenticated`), fn + " must revoke client/public execution");
  assert.ok(migration.includes(`GRANT EXECUTE ON FUNCTION public.${fn}(text) TO service_role`), fn + " must grant only the webhook service role");
}
console.log("WhatsApp staff read-scope structural checks passed: identity, shop, active branch, order linkage, product balances, hidden totals, SECURITY DEFINER/search_path, and RPC ACLs.");
