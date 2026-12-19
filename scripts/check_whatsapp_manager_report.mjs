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

const branchTables = await readFile(new URL("../supabase/migrations/20261214051433_whatsapp_branch_procurement_tables.sql", import.meta.url), "utf8");
const branchCore = await readFile(new URL("../supabase/migrations/20261214051455_whatsapp_branch_procurement_workflow_core.sql", import.meta.url), "utf8");
const branchWorkflow = await readFile(new URL("../supabase/migrations/20261214051524_whatsapp_branch_procurement_workflow.sql", import.meta.url), "utf8");
const branchDemand = await readFile(new URL("../supabase/migrations/20261214051600_whatsapp_branch_procurement_demand_snapshot.sql", import.meta.url), "utf8");
const branchIdempotency = await readFile(new URL("../supabase/migrations/20261214051700_whatsapp_branch_procurement_conversion_idempotency.sql", import.meta.url), "utf8");
const claimsBase = await readFile(new URL("../supabase/migrations/20261214100000_whatsapp_supplier_claims_returns.sql", import.meta.url), "utf8");
const claimsReturns = await readFile(new URL("../supabase/migrations/20261214101000_whatsapp_supplier_claim_replacement_and_returns.sql", import.meta.url), "utf8");
const claimsVariant = await readFile(new URL("../supabase/migrations/20261216150000_variant_aware_supplier_claims.sql", import.meta.url), "utf8");

// Branch procurement: staff can only work in their assigned location and their own draft.
assert.ok(branchCore.includes("v_role='staff' AND NOT EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access"));
assert.ok(branchCore.includes("Only the request creator can edit this draft"));
assert.ok(branchCore.includes("Only the request creator can submit this draft"));
assert.ok(branchCore.includes("a.sender_hash=p_sender_hash AND a.location_id=v_req.location_id"));
assert.ok(branchWorkflow.includes("v_req.status<>'submitted'"));
assert.ok(branchWorkflow.includes("Requester cannot approve own branch request"));
assert.ok(branchWorkflow.includes("v_req.requester_role='manager' AND v_role<>'owner'"));
assert.ok(branchWorkflow.includes("v_req.status<>'approved'"));
assert.ok(branchWorkflow.includes("Approved branch request not found"));
assert.ok(branchWorkflow.includes("v_req.location_id"));
assert.ok(branchIdempotency.includes("v_req.status='converted' AND v_req.converted_purchase_order_id IS NOT NULL"));
assert.ok(branchDemand.includes("Active merchant operator required"));
assert.ok(branchDemand.includes("a.location_id=r.location_id AND a.sender_hash=p_sender_hash"));
assert.ok(branchTables.includes("requester_role IN ('owner','manager','staff')"));
assert.ok(branchTables.includes("FOREIGN KEY(shop_id,location_id) REFERENCES private.inventory_locations(shop_id,id)"));
assert.ok(branchWorkflow.includes("Goods must be received at the branch destination assigned to this purchase order"));
for (const signature of [
  "whatsapp_create_branch_purchase_request(uuid,text,text,text,text)",
  "whatsapp_add_branch_purchase_request_item(uuid,text,text,bigint,numeric,text)",
  "whatsapp_submit_branch_purchase_request(uuid,text,text)",
  "whatsapp_approve_branch_purchase_request(uuid,text,text,text)",
  "whatsapp_reject_branch_purchase_request(uuid,text,text,text)",
  "whatsapp_convert_branch_request_to_po(uuid,text,text,text)",
  "whatsapp_branch_purchase_request_snapshot(uuid,text)"
]) {
  const sourceSql = signature.startsWith("whatsapp_create_branch") || signature.startsWith("whatsapp_add_branch") || signature.startsWith("whatsapp_submit_branch") ? branchCore : branchWorkflow;
  assert.ok(sourceSql.includes(`REVOKE ALL ON FUNCTION public.${signature} FROM PUBLIC,anon,authenticated`), `Missing branch RPC revoke: ${signature}`);
  assert.ok(sourceSql.includes(`GRANT EXECUTE ON FUNCTION public.${signature} TO service_role`), `Missing branch service_role grant: ${signature}`);
}

// Supplier claims/returns: webhook role gates and service-role-only RPC access.
for (const message of [
  "Kufungua dai la supplier kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Kufungua dai la variant kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Kurekodi jibu la supplier kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Kurekodi kurudisha bidhaa kwa supplier kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Kupokea bidhaa za kubadilishiwa kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Kufunga dai kunaruhusiwa kwa mmiliki au meneja pekee.",
  "Orodha ya madai inapatikana kwa mmiliki au meneja pekee."
]) assert.ok(source.includes(message), `Missing supplier claim role gate: ${message}`);

for (const signature of [
  "whatsapp_open_supplier_claim(uuid,text,text,bigint,text,uuid,uuid)",
  "whatsapp_respond_supplier_claim(uuid,text,boolean,text,text,uuid,uuid)",
  "whatsapp_settle_supplier_claim(uuid,text,text,uuid,uuid)",
  "whatsapp_supplier_claim_snapshot(uuid)",
  "whatsapp_return_supplier_claim_goods(uuid,text,bigint,text,uuid,uuid)",
  "whatsapp_receive_supplier_claim_replacement(uuid,text,text,bigint,bigint,text,uuid,uuid)"
]) {
  const sourceSql = signature.includes("return_supplier") || signature.includes("receive_supplier") ? claimsReturns : claimsBase;
  assert.ok(sourceSql.includes(`REVOKE ALL ON FUNCTION public.${signature} FROM PUBLIC,anon,authenticated`), `Missing supplier claim revoke: ${signature}`);
  assert.ok(sourceSql.includes(`GRANT EXECUTE ON FUNCTION public.${signature} TO service_role`), `Missing supplier claim service_role grant: ${signature}`);
}
assert.ok(claimsReturns.includes("Supplier must accept claim before goods are returned"));
assert.ok(claimsReturns.includes("Only accepted replacement claims can receive replacement goods"));
assert.ok(claimsReturns.includes("Blocked inventory is insufficient at the source location"));
assert.ok(claimsVariant.includes("v_role not in ('owner','manager')"));
assert.ok(claimsVariant.includes("Request ID already used with different variant claim details"));
assert.ok(claimsVariant.includes("Request ID already used with different replacement details"));
