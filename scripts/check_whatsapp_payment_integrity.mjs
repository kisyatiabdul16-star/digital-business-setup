import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const dashboard = await readFile(new URL("../dashboard.html", import.meta.url), "utf8");
const finance = await readFile(new URL("../finance.html", import.meta.url), "utf8");
const adminPage = await readFile(new URL("../platform-admin.html", import.meta.url), "utf8");
const deactivation = await readFile(new URL("../supabase/migrations/20261218131020_remove_customer_sale_payment_workflows.sql", import.meta.url), "utf8");
const legacyDeactivation = await readFile(new URL("../supabase/migrations/20261219170000_revoke_legacy_customer_sale_entry_points.sql", import.meta.url), "utf8");
const financeMigration = await readFile(new URL("../supabase/migrations/20261218131543_remove_customer_sale_payments_from_finance_snapshots.sql", import.meta.url), "utf8");

for (const token of [
  "whatsapp_create_order_payment_intent",
  "whatsapp_record_order_cash_collection",
  "whatsapp_record_order_payment_result",
  "whatsapp_customer_credit_cash_payment",
  "KHAN_PAY_COD_",
  "POKEA TASLIMU",
  "DENI LIPA",
  "whatsapp_complete_checkout_flow",
  "payment_status",
  "verified_paid_total",
  "unpaid_total",
  "whatsapp_customer_credit_statement",
  "whatsapp_customer_credit_add",
  "whatsapp_customer_credit_summary",
  "KHAN_MY_CREDIT",
  "KM_DEBTS",
  "DENI LANGU",
  "DENI ONGEZA",
]) assert.ok(!webhook.includes(token), "Webhook still contains a prohibited customer payment/debt workflow: " + token);

for (const token of ["finance_request_refund","finance_approve_refund","refundForm","paymentSelect"]) {
  assert.ok(!finance.includes(token), "Finance UI still contains sale refund workflow: " + token);
}
assert.ok(!dashboard.includes("seller_verified_payment_trend"));
for (const token of ["mPaidOrders","mPaymentIntents","mPaymentIntentsPending","paymentIntentsTotal"]) {
  assert.ok(!adminPage.includes(token), "Platform admin still contains payment metric: " + token);
}
for (const token of [
  "whatsapp_create_order_payment_intent",
  "whatsapp_record_order_cash_collection",
  "whatsapp_record_order_payment_result",
  "whatsapp_customer_credit_cash_payment",
  "finance_request_refund",
  "finance_approve_refund",
  "whatsapp_payment_reconciliation_snapshot",
  "whatsapp_payment_recovery_queue",
]) assert.ok(deactivation.includes("REVOKE ALL ON FUNCTION public."+token), "Missing server-side deactivation: " + token);

for (const token of [
  "whatsapp_customer_credit_add",
  "whatsapp_customer_credit_summary",
  "whatsapp_customer_credit_statement",
  "whatsapp_create_checkout_flow_session",
  "whatsapp_expire_checkout_flow_session",
  "whatsapp_set_shop_checkout_flow_id",
]) assert.ok(legacyDeactivation.includes("REVOKE ALL ON FUNCTION public."+token), "Missing legacy RPC revocation: " + token);
assert.match(legacyDeactivation,/REVOKE ALL ON FUNCTION private\.finance_request_refund_impl/);
assert.match(legacyDeactivation,/REVOKE ALL ON FUNCTION private\.finance_approve_refund_impl/);
assert.ok(financeMigration.includes("fulfilled_sales_value"));
assert.ok(!financeMigration.includes("order_payment_intents"));
assert.ok(!financeMigration.includes("order_payment_refunds"));
assert.match(webhook,/whatsapp_begin_order_delivery_location/);
console.log("Khan Digital customer-sale payment paths are absent from application contracts and legacy database entry points are revoked.");
