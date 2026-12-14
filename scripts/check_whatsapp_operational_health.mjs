import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261214080000_whatsapp_operational_health_snapshot.sql", import.meta.url), "utf8");
const docs = await readFile(new URL("../docs/WHATSAPP-OPERATIONAL-HEALTH.md", import.meta.url), "utf8");

assert.match(migration, /create or replace function public\.whatsapp_operational_health_snapshot\(\)/i);
assert.match(migration, /security definer/i);
assert.match(migration, /set search_path = ''/i);
assert.match(migration, /revoke all .* from public, anon, authenticated/i);
assert.match(migration, /grant execute .* to service_role/i);
assert.match(migration, /whatsapp_notification_scheduler_snapshot/);
assert.match(migration, /stale_received_events/);
assert.match(migration, /ambiguous_send_reviews/);
assert.match(migration, /expired_active_tokens/);
assert.doesNotMatch(migration, /customer_phone|sender_hash|access_token_secret_id\s*,/i);
assert.match(docs, /read-only/i);
assert.match(docs, /WABA/i);
assert.match(docs, /does not send/i);

console.log("KhanWHSP operational health snapshot checks passed.");
