import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const staffScope = await readFile(new URL("../supabase/migrations/20261214260000_whatsapp_staff_inventory_location_scope.sql", import.meta.url), "utf8");
const stockWriteScope = await readFile(new URL("../supabase/migrations/20261215184036_whatsapp_multi_location_inventory_commands.sql", import.meta.url), "utf8");
const productOrderControls = await readFile(new URL("../supabase/migrations/20261213111829_whatsapp_manager_product_order_controls.sql", import.meta.url), "utf8");
assert.match(source, /whatsapp_manager_business_report/);
assert.match(source, /RIPOTI YA BIASHARA/);
assert.match(source, /RIPOTI — takwimu za oda na shughuli za siku 7 zilizopita/);
assert.match(source, /report\.fulfilled_sales_value/);
assert.ok(!source.includes("report.credit_outstanding"), "Customer debt must not appear in business reports.");
assert.match(source, /Permission denied/);
assert.ok(!source.includes("report.paid_total") && !source.includes("report.unpaid_total"));
assert.match(source, /const canViewOrderAmounts = \["owner", "manager"\]/);
assert.match(source, /canViewOrderAmounts \? " · " \+ money\(order\.total, order\.currency\) : ""/);
assert.ok(source.includes('const visibleRows = role === "staff"'));
assert.ok(source.includes('["KM_SUMMARY", "KM_PRODUCTS", "KM_ORDERS", "KM_STOCK"]'));
assert.ok(staffScope.includes("v_role = 'staff' AND NOT EXISTS"));
assert.ok(staffScope.includes("a.sender_hash = p_sender_hash"));
assert.ok(staffScope.includes("Staff location access not assigned"));
assert.ok(staffScope.includes("v_role IN ('owner','manager')"));
assert.ok(stockWriteScope.includes("IF v_role='staff' AND NOT EXISTS ("));
assert.ok(stockWriteScope.includes("a.sender_hash=p_sender_hash AND a.location_id=v_location_id"));
assert.ok(productOrderControls.split("v_role NOT IN ('owner','manager')").length - 1 >= 4,
  "Product price and order status prepare/confirm RPCs must remain owner/manager only.");
console.log("WhatsApp seven-day completed-order business report checks passed.");
