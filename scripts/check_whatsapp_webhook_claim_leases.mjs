import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const migration = await readFile(new URL("../supabase/migrations/20261213200000_whatsapp_webhook_claim_leases.sql", import.meta.url), "utf8");

assert.match(webhook, /const claimToken=crypto\.randomUUID\(\)/);
assert.match(webhook, /p_claim_token:claimToken/);
assert.match(webhook, /p_provider_message_id:String\(message\.id\),p_claim_token:claimToken,p_status:"processed"/);
assert.match(webhook, /p_provider_message_id:String\(message\.id\),p_claim_token:claimToken,p_status:"failed"/);
assert.match(migration, /claim_token text/);
assert.match(migration, /processing_status='failed'/);
assert.match(migration, /received_at < pg_catalog\.now\(\) - interval '5 minutes'/);
assert.match(migration, /attempt_count<5/);
assert.match(migration, /payload_hash=EXCLUDED\.payload_hash/);
assert.match(migration, /receiver_phone_number_id=EXCLUDED\.receiver_phone_number_id/);
assert.match(migration, /sender_hash=EXCLUDED\.sender_hash/);
assert.match(migration, /claim_token=p_claim_token/);
assert.match(migration, /processing_status='received'/);
assert.match(migration, /DROP FUNCTION public\.whatsapp_record_webhook_event\(text,text,text,text,text\)/);
assert.match(migration, /DROP FUNCTION public\.whatsapp_finish_webhook_event\(text,text,text\)/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_record_webhook_event\(text,text,text,text,text,text\) TO service_role/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_finish_webhook_event\(text,text,text,text\) TO service_role/);
console.log("KhanWHSP webhook claim lease contract checks passed.");
