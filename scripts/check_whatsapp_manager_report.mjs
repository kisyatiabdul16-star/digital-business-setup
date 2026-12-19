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

const supplierPurchase = await readFile(new URL("../supabase/migrations/20261213223000_whatsapp_supplier_purchase_orders.sql", import.meta.url), "utf8");
const supplierFinance = await readFile(new URL("../supabase/migrations/20261214110000_whatsapp_supplier_finance_invoices_payments_credit_notes.sql", import.meta.url), "utf8");
const purchaseApproval = await readFile(new URL("../supabase/migrations/20261214113000_whatsapp_purchase_approval_engine.sql", import.meta.url), "utf8");
const deliveryEngine = await readFile(new URL("../supabase/migrations/20261213163836_whatsapp_delivery_fulfillment_engine.sql", import.meta.url), "utf8");

// Supplier/procurement commands must remain owner/manager-gated at the webhook boundary.
// Their database RPCs are service_role-only, never directly executable by browser roles.
for (const message of [
  "Usajili wa supplier unaruhusiwa kwa mmiliki au meneja pekee.",
  "Kuandaa manunuzi kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Kusajili ankara ya supplier kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Kurekodi malipo ya supplier kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Kurekodi supplier credit note kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Kupokea bidhaa kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Kutuma purchase order kunaruhusiwa kwa mmiliki au meneja pekee."
]) assert.ok(source.includes(message), `Missing procurement role guard: ${message}`);

for (const signature of [
  "whatsapp_create_supplier(uuid,text,text,text)",
  "whatsapp_create_purchase_order(uuid,uuid,uuid,bigint,numeric,text,uuid)"
]) {
  assert.ok(supplierPurchase.includes(`REVOKE ALL ON FUNCTION public.${signature} FROM PUBLIC,anon,authenticated`));
  assert.ok(supplierPurchase.includes(`GRANT EXECUTE ON FUNCTION public.${signature} TO service_role`));
}
for (const signature of [
  "whatsapp_register_supplier_invoice(uuid,text,text,numeric,date,date,text,uuid,uuid)",
  "whatsapp_record_supplier_invoice_payment(uuid,text,numeric,text,text,text,uuid,uuid)",
  "whatsapp_apply_supplier_credit_note(uuid,text,text,text,numeric,text,uuid,uuid)"
]) {
  assert.ok(supplierFinance.includes(`REVOKE ALL ON FUNCTION public.${signature} FROM PUBLIC,anon,authenticated`));
  assert.ok(supplierFinance.includes(`GRANT EXECUTE ON FUNCTION public.${signature} TO service_role`));
}
assert.ok(purchaseApproval.includes("operator_role IN ('owner','manager')"));
assert.ok(purchaseApproval.includes("Owner-requested purchase requires owner approval"));
assert.ok(purchaseApproval.includes("Purchase exceeds manager approval limit"));
assert.ok(purchaseApproval.includes("Requester cannot approve own purchase"));
assert.ok(source.includes("Kutuma purchase order kunaruhusiwa kwa mmiliki au meneja pekee."));
assert.ok(deliveryEngine.includes("v_role not in ('owner','manager')"));
assert.ok(deliveryEngine.includes("Permission denied"));
assert.ok(source.includes("Mmiliki au meneja pekee ndiye anayeweza kusimamia delivery."));
