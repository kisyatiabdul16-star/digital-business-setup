import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261214083500_whatsapp_webhook_recovery_snapshot.sql", import.meta.url), "utf8");
const docs = await readFile(new URL("../docs/WHATSAPP-WEBHOOK-RECOVERY.md", import.meta.url), "utf8");

assert.match(migration, /create or replace function public\.whatsapp_webhook_recovery_snapshot\(\)/i);
assert.match(migration, /security definer/i);
assert.match(migration, /set search_path = ''/i);
assert.match(migration, /revoke all .* from public, anon, authenticated/i);
assert.match(migration, /grant execute .* to service_role/i);
assert.match(migration, /dead_letter_count/);
assert.match(migration, /automatic_replay_enabled', false/);
assert.match(migration, /sha256/);
assert.doesNotMatch(migration, /payload jsonb|raw_payload|customer_phone|access_token/i);
assert.match(docs, /does not replay/i);
assert.match(docs, /payload is not retained/i);
console.log("KhanWHSP webhook recovery snapshot checks passed.");
