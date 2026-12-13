import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213172000_whatsapp_operator_invitation_engine.sql", import.meta.url), "utf8");
const labels = await readFile(new URL("../supabase/migrations/20261213172100_whatsapp_operator_invite_labels_and_audit_fix.sql", import.meta.url), "utf8");
const cleanup = await readFile(new URL("../supabase/migrations/20261213172200_whatsapp_operator_invitation_cleanup_indexes.sql", import.meta.url), "utf8");
const revokeConfirmation = await readFile(new URL("../supabase/migrations/20261213175400_confirm_operator_revocation.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const docs = await readFile(new URL("../docs/WHATSAPP-STORE-MANAGER.md", import.meta.url), "utf8");

for (const token of [
  "private.whatsapp_operator_invites",
  "Only shop owner can invite operators",
  "Only shop owner can revoke operators",
  "whatsapp_complete_operator_invite",
  "wrong_sender",
  "expires_at",
  "alter column user_id drop not null",
]) assert.ok(migration.includes(token), `Invitation migration missing: ${token}`);

for (const token of [
  "display_name",
  "gen_random_uuid(),'operator_join'",
  "whatsapp_manager_create_operator_invite(text,text,text,text,text)",
]) assert.ok(labels.includes(token), `Invitation labels/audit migration missing: ${token}`);

assert.ok(cleanup.includes("whatsapp_operator_invites_expiry_idx"), "Invite expiry index missing");
assert.ok(cleanup.includes("drop function if exists public.whatsapp_manager_create_operator_invite(text,text,text,text)"), "Unused invite overload not removed");
assert.match(webhook, /JIUNGE\\s\+\(\[0-9\]\{8\}\)/);
assert.match(webhook, /ONGEZA\\s\+MFANYAKAZI/);
assert.match(webhook, /ONDOA\\s\+MFANYAKAZI/);
assert.match(webhook, /whatsapp_manager_create_operator_invite/);
assert.match(webhook, /whatsapp_manager_prepare_operator_revoke/);
assert.match(webhook, /whatsapp_manager_confirm_operator_revoke/);
assert.ok(revokeConfirmation.includes("Only shop owner can revoke operators") || revokeConfirmation.includes("v_role<>'owner'"), "Owner-only revoke guard missing");
assert.ok(revokeConfirmation.includes("confirmation_expired"), "Operator revoke confirmation expiry missing");
assert.match(webhook, /whatsapp_manager_list_operators/);
assert.ok(docs.includes("## WhatsApp staff and role management"), "Staff management docs missing");

console.log("WhatsApp operator invitation and role-management checks passed.");
