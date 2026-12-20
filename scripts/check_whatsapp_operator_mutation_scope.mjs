import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261220160000_whatsapp_operator_mutation_scope.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const test = await readFile(new URL("./test_whatsapp_operator_mutation_scope.sql", import.meta.url), "utf8");
const migrationPrep = await readFile(new URL("./prepare_pr_migrations.mjs", import.meta.url), "utf8");
const workflow = await readFile(new URL("../.github/workflows/dbs-quality.yml", import.meta.url), "utf8");

const protectedRpcs = [
  "whatsapp_create_supplier_authorized",
  "whatsapp_create_purchase_order_authorized",
  "whatsapp_create_purchase_order_by_name_authorized",
  "whatsapp_register_supplier_invoice_authorized",
  "whatsapp_record_supplier_invoice_payment_authorized",
  "whatsapp_apply_supplier_credit_note_authorized",
  "whatsapp_receive_purchase_order_authorized",
  "whatsapp_receive_purchase_order_inspected_authorized",
  "whatsapp_submit_purchase_order_authorized",
  "whatsapp_set_purchase_order_commitment_authorized",
];

assert.match(migration, /o\.status='active'[\s\S]*o\.revoked_at IS NULL[\s\S]*s\.status='active'/i);
assert.match(migration, /o\.operator_role <> 'owner' OR o\.user_id = s\.owner_id/i);
assert.match(migration, /WHERE o\.sender_hash=p_sender_hash AND o\.status='active' AND o\.revoked_at IS NULL/i);
for (const name of protectedRpcs) {
  assert.ok(migration.includes(`FUNCTION public.${name}(`), `missing guarded overload: ${name}`);
  assert.ok(migration.includes(`GRANT EXECUTE ON FUNCTION public.${name}(`), `missing service-role grant: ${name}`);
}
for (const name of protectedRpcs.filter(n => n !== "whatsapp_create_purchase_order_authorized")) {
  const start = webhook.indexOf(`rpc("${name}"`);
  assert.notEqual(start, -1, `missing webhook call: ${name}`);
  const end = webhook.indexOf("});", start);
  assert.notEqual(end, -1, `unterminated webhook call: ${name}`);
  assert.match(webhook.slice(start, end), /p_sender_hash\s*:\s*senderHash/, `${name} must pass sender identity to SQL`);
}
assert.match(migration, /public\.whatsapp_create_purchase_order_authorized\(p_shop_id,p_sender_hash,v_supplier,v_product/);
assert.match(test, /Staff reached protected mutation RPC/);
assert.match(test, /v_result := public\\.whatsapp_create_purchase_order_by_name_authorized\\(/);
assert.doesNotMatch(test, /v_result := public\\.whatsapp_create_purchase_order_by_name\\(/);
assert.match(test, /Legacy RPC compatibility path is not service-role-only/);
assert.match(migration, /Legacy service-role-only RPCs remain until the new Edge Function is verified/);
assert.ok(!migration.includes("DROP FUNCTION IF EXISTS public.whatsapp_"), "legacy RPCs must remain for rolling deployment");
assert.match(test, /cross-branch staff attempt/);
assert.match(test, /Staff dispatched a stock transfer/);
assert.match(test, /Staff is not assigned to destination branch/);
assert.match(test, /Transfer receipt retry was not idempotent/);
assert.match(test, /revoked_at set/);
assert.match(test, /owner-link integrity/);
assert.match(test, /wrong_sender/);
assert.match(test, /expired_or_used/);
assert.match(test, /already an active operator/);
assert.match(migrationPrep, /Keeping merged baseline migration pending for isolated CI application/);
assert.match(migrationPrep, /20261219160000_scope_whatsapp_staff_reads_to_assigned_locations\.sql/);
assert.match(workflow, /test_whatsapp_operator_mutation_scope\.sql/);
assert.ok(migration.includes("REVOKE ALL ON FUNCTION public.whatsapp_manager_context(text) FROM PUBLIC, anon, authenticated"));
assert.ok(migration.includes("REVOKE ALL ON FUNCTION public.whatsapp_manager_create_operator_invite("));
console.log("WhatsApp operator mutation scope checks passed.");
