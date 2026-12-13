import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const migration = await readFile(new URL("../supabase/migrations/20261213190000_whatsapp_checkout_flow_sessions.sql", import.meta.url), "utf8");
const followup = await readFile(new URL("../supabase/migrations/20261213191000_whatsapp_checkout_flow_order_reference.sql", import.meta.url), "utf8");
const perShop = await readFile(new URL("../supabase/migrations/20261213192000_whatsapp_checkout_flow_per_shop.sql", import.meta.url), "utf8");
const paymentPreference = await readFile(new URL("../supabase/migrations/20261213193000_order_checkout_payment_preference.sql", import.meta.url), "utf8");

assert.match(webhook, /connection\.checkout_flow_id/);
assert.match(webhook, /type:\s*"flow"/);
assert.match(webhook, /flow_message_version:\s*"3"/);
assert.match(webhook, /flow_token:\s*flowToken/);
assert.match(webhook, /interactive\?\.type\s*\|\|\s*""\)\s*===\s*"nfm_reply"/);
assert.match(webhook, /JSON\.parse\(String\(message\.interactive\?\.nfm_reply\?\.response_json/);
assert.match(webhook, /whatsapp_complete_checkout_flow/);
assert.match(webhook, /p_sender_hash:\s*senderHash/);
assert.match(webhook, /p_phone_number_id:\s*phoneNumberId/);
assert.match(webhook, /p_order_id:\s*String\(checkout\?\.order_id/);
assert.match(migration, /expires_at timestamptz NOT NULL DEFAULT \(now\(\) \+ interval '20 minutes'\)/);
assert.match(migration, /sender_hash text NOT NULL/);
assert.match(migration, /status <> 'pending'/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_complete_checkout_flow/);
assert.match(followup, /RETURNS TABLE\(order_id uuid, order_reference text/);
assert.match(followup, /GRANT EXECUTE ON FUNCTION public\.whatsapp_complete_checkout_flow.*TO service_role/s);
assert.doesNotMatch(webhook, /response_json\s*\)\s*\);\s*console\.(log|info)/);
console.log("KhanWHSP WhatsApp checkout Flow webhook contract checks passed.");
