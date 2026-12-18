import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261215175327_whatsapp_finance_owner_bridge.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");

for (const name of [
  "whatsapp_finance_owner_context",
  "whatsapp_finance_workspace",
  "whatsapp_finance_report",
  "whatsapp_finance_record_expense",
]) assert.ok(migration.includes(name), name);

assert.match(migration, /o\.sender_hash\s*=\s*p_sender_hash/);
assert.match(migration, /o\.operator_role\s*=\s*'owner'/);
assert.match(migration, /o\.user_id\s*=\s*s\.owner_id/);
assert.match(migration, /s\.status\s*=\s*'active'/);
assert.match(migration, /SET search_path\s*=\s*''/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_finance_workspace\(text\)\s+FROM PUBLIC, anon, authenticated/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_finance_workspace\(text\) TO service_role/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_finance_report/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_finance_report/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_finance_record_expense/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_finance_record_expense/);
assert.match(migration, /set_config\('request\.jwt\.claim\.sub', v_owner_id::text, true\)/);
assert.match(migration, /private\.finance_record_expense_impl/);

for (const command of ["FEDHA", "RIPOTI FEDHA", "MATUMIZI"]) assert.ok(webhook.includes(command), command);
assert.match(webhook, /whatsapp_finance_workspace/);
assert.match(webhook, /whatsapp_finance_report/);
assert.match(webhook, /whatsapp_finance_record_expense/);
assert.match(webhook, /isFinanceOwner/);
assert.match(webhook, /crypto\.randomUUID\(\)/);

assert.ok(webhook.includes('handleCommand(senderHash, command, String(message.id || ""), sender)'));
assert.ok(webhook.includes('handleCommand(senderHash,incomingText,String(message.id || ""),sender)'));

console.log("KhanWHSP WhatsApp finance bridge checks passed.");
