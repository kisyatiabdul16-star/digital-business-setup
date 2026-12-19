import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
const migration=await readFile(new URL("../supabase/migrations/20261214100000_whatsapp_supplier_claims_returns.sql",import.meta.url),"utf8");
const indexMigration=await readFile(new URL("../supabase/migrations/20261214101500_whatsapp_supplier_claim_return_replacement_indexes.sql",import.meta.url),"utf8");
const inventoryMigration=await readFile(new URL("../supabase/migrations/20261214101000_whatsapp_supplier_claim_replacement_and_returns.sql",import.meta.url),"utf8");
const variantMigration=await readFile(new URL("../supabase/migrations/20261216150000_variant_aware_supplier_claims.sql",import.meta.url),"utf8");
const authorizedMigration=await readFile(new URL("../supabase/migrations/20261219103000_supplier_claim_rpc_operator_context.sql",import.meta.url),"utf8");
const webhook=await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts",import.meta.url),"utf8");
const docs=await readFile(new URL("../docs/WHATSAPP-SUPPLIER-CLAIMS-RETURNS.md",import.meta.url),"utf8");
for(const token of ["whatsapp_supplier_claims","whatsapp_supplier_claim_events","whatsapp_open_supplier_claim_authorized","whatsapp_respond_supplier_claim_authorized","whatsapp_settle_supplier_claim_authorized","whatsapp_supplier_claim_snapshot_authorized"]) assert.ok(migration.includes(token),token);
for(const token of ["whatsapp_supplier_claim_returns","whatsapp_supplier_claim_replacements","whatsapp_return_supplier_claim_goods_authorized","whatsapp_receive_supplier_claim_replacement_authorized","adjustment_out","replacement_received","replacement_good_units","quantity_returned"]) assert.ok(inventoryMigration.includes(token),token);
for(const token of ["whatsapp_supplier_claim_returns_shop_fk_idx","whatsapp_supplier_claim_returns_receipt_fk_idx","whatsapp_supplier_claim_replacements_shop_fk_idx"]) assert.ok(indexMigration.includes(token),token);
assert.match(migration,/source_receipt_id uuid NOT NULL/);
assert.match(migration,/UNIQUE\(shop_id,request_id\)/);
assert.match(migration,/SET search_path TO ''/);
assert.match(migration,/REVOKE ALL ON FUNCTION public\.whatsapp_open_supplier_claim/);
assert.match(migration,/GRANT EXECUTE ON FUNCTION public\.whatsapp_open_supplier_claim.*TO service_role/s);
assert.match(migration,/ENABLE ROW LEVEL SECURITY/);
assert.match(webhook,/CLAIM\\s\+FUNGUA/);
assert.match(webhook,/CLAIM\\s\+JIBU/);
assert.match(webhook,/CLAIM\\s\+FUNGA/);
assert.match(webhook,/whatsapp_supplier_claim_snapshot/);
assert.match(webhook,/CLAIMS/);
assert.ok(webhook.includes("CLAIM\\s+RUDISHA"));
assert.ok(webhook.includes("CLAIM\\s+BADILISHA"));
assert.match(inventoryMigration,/on_hand=on_hand-p_quantity,blocked=blocked-p_quantity/);
assert.match(inventoryMigration,/on_hand=on_hand\+p_quantity,blocked=blocked\+p_quantity_damaged/);
assert.match(inventoryMigration,/Replacement claims must be settled by receiving and inspecting replacement goods/);
assert.match(docs,/does not automatically issue refunds or pay the supplier/i);
assert.match(docs,/append-only audit events/i);

// Every state-changing supplier-claim command must enforce the owner/manager
// boundary in the webhook before its service-role RPC is called.
const guardedClaimCalls = [
  [/const claimOpenMatch=[\s\S]*?if\(claimOpenMatch\)\s*\{/, "whatsapp_open_supplier_claim_authorized"],
  [/const claimResponseMatch=[\s\S]*?if\(claimResponseMatch\)\s*\{/, "whatsapp_respond_supplier_claim_authorized"],
  [/const claimReturnMatch=[\s\S]*?if\(claimReturnMatch\)\s*\{/, "whatsapp_return_supplier_claim_goods_authorized"],
  [/const claimReplacementMatch=[\s\S]*?if\(claimReplacementMatch\)\s*\{/, "whatsapp_receive_supplier_claim_replacement_authorized"],
  [/const claimCloseMatch=[\s\S]*?if\(claimCloseMatch\)\s*\{/, "whatsapp_settle_supplier_claim_authorized"],
  [/if\(\/\^CLAIMS\$\/i\.test\(message\)\)\s*\{/, "whatsapp_supplier_claim_snapshot_authorized"],
];
for (const [branchPattern, rpcName] of guardedClaimCalls) {
  const branch = webhook.match(branchPattern);
  assert.ok(branch, `missing supplier claim handler for ${rpcName}`);
  const start = branch.index + branch[0].length;
  const rpcAt = webhook.indexOf(`admin.rpc("${rpcName}"`, start);
  assert.ok(rpcAt >= start && rpcAt - start < 900, `${rpcName} must be called inside its command handler`);
  const guardText = webhook.slice(start, rpcAt);
  assert.match(guardText, /!\["owner","manager"\]\.includes\(String\(operator\.operator_role\s*\|\|?\s*""\)\.toLowerCase\(\)\)/,
    `${rpcName} must have an owner/manager guard before RPC`);
}
assert.match(variantMigration,/public\.whatsapp_manager_context\(p_sender_hash\)/);
assert.match(variantMigration,/v_role not in \('owner','manager'\)/);
assert.match(variantMigration,/REVOKE ALL ON FUNCTION public\.whatsapp_open_variant_supplier_claim.*FROM PUBLIC,anon,authenticated/i);
assert.match(variantMigration,/GRANT EXECUTE ON FUNCTION public\.whatsapp_open_variant_supplier_claim.*TO service_role/i);
// Legacy service-role RPCs are no longer directly callable. The webhook can
// invoke only wrappers that derive shop and actor identity from sender context.
const protectedFunctions = [
  "whatsapp_open_supplier_claim_authorized",
  "whatsapp_respond_supplier_claim_authorized",
  "whatsapp_settle_supplier_claim_authorized",
  "whatsapp_supplier_claim_snapshot_authorized",
  "whatsapp_return_supplier_claim_goods_authorized",
  "whatsapp_receive_supplier_claim_replacement_authorized",
];
for (const fn of protectedFunctions) {
  assert.ok(authorizedMigration.includes(`REVOKE ALL ON FUNCTION public.${fn}(`), `legacy revoke missing: ${fn}`);
  assert.ok(authorizedMigration.includes(`public.${fn}_authorized(`), `authorized wrapper missing: ${fn}`);
}
assert.equal(authorizedMigration.split("public.whatsapp_manager_context(p_sender_hash)").length-1,6,
  "all six wrappers must validate the active sender context");
assert.equal(authorizedMigration.split("COALESCE(v_context.operator_role,'') NOT IN ('owner','manager')").length-1,6,
  "all six wrappers must enforce owner/manager roles");
for (const fn of protectedFunctions) {
  assert.ok(webhook.includes(`admin.rpc("${fn}_authorized"`), `webhook wrapper call missing: ${fn}`);
  assert.ok(!webhook.includes(`admin.rpc("${fn}"`), `webhook must not call legacy RPC: ${fn}`);
}
assert.match(authorizedMigration,/SET search_path TO ''/);
assert.ok(authorizedMigration.includes("GRANT EXECUTE ON FUNCTION public.whatsapp_open_supplier_claim_authorized(text,text,text,bigint,text,uuid) TO service_role;"));
assert.ok(authorizedMigration.includes("GRANT EXECUTE ON FUNCTION public.whatsapp_receive_supplier_claim_replacement_authorized(text,text,text,bigint,bigint,text,uuid) TO service_role;"));
console.log("KhanWHSP supplier claims and returns checks passed.");
