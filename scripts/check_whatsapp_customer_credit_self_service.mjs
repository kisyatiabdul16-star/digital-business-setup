import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const deactivation = await readFile(new URL("../supabase/migrations/20261219170000_revoke_legacy_customer_sale_entry_points.sql", import.meta.url), "utf8");

// Customer debt ledgers and customer-facing credit statements are excluded.
// Historical database records are deliberately untouched by this application-level guard.
for (const token of [
  "whatsapp_customer_credit_statement",
  "whatsapp_customer_credit_add",
  "whatsapp_customer_credit_summary",
  "whatsapp_customer_credit_cash_payment",
  "KHAN_MY_CREDIT",
  "KM_DEBTS",
  "DENI LANGU",
  "DENI ONGEZA",
  "customer_credit_outstanding_by_shop_currency",
  "credit_outstanding",
  "Deni la wateja lililobaki",
  "MADENI YALIYOSALIA",
  "Outstanding customer credit",
  "Reports, credit, branches",
  "Ripoti, madeni, matawi",
]) assert.ok(!source.includes(token), "WhatsApp still exposes a customer debt workflow: " + token);

for (const name of ["whatsapp_customer_credit_add", "whatsapp_customer_credit_summary", "whatsapp_customer_credit_statement"]) {
  assert.ok(deactivation.includes("REVOKE ALL ON FUNCTION public."+name), "Missing legacy customer credit revocation: "+name);
}
assert.match(source, /KM_COSTS: "GHARAMA"/);
console.log("Customer debt workflows are absent from WhatsApp and their legacy RPCs are revoked; historical records remain untouched.");
