import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261214042000_whatsapp_customer_notification_preferences.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
assert.match(migration, /whatsapp_customer_notification_preferences/);
assert.match(migration, /PRIMARY KEY \(shop_id, sender_hash\)/);
assert.match(migration, /order_updates_enabled boolean NOT NULL DEFAULT false/);
assert.match(migration, /HMAC hashed, never a raw phone number/);
assert.match(migration, /REVOKE ALL ON TABLE private\.whatsapp_customer_notification_preferences FROM PUBLIC, anon, authenticated/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_set_customer_order_notifications\(uuid,text,boolean\) FROM PUBLIC, anon, authenticated/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_set_customer_order_notifications\(uuid,text,boolean\) TO service_role/);
assert.match(migration, /SET search_path = ''/);
assert.match(webhook, /whatsapp_set_customer_order_notifications/);
assert.match(webhook, /whatsapp_get_customer_order_notification_preferences/);
assert.match(webhook, /\^\(STOP\|ACHA\|ZIMA TAARIFA\|SIMAMISHA TAARIFA\)\$/);
assert.match(webhook, /\^\(ANZA\|START\|WASHA TAARIFA\)\$/);
assert.match(webhook, /\^\(TAARIFA\|TAARIFA ZANGU\)\$/);
console.log("KhanWHSP customer notification preference checks passed.");
