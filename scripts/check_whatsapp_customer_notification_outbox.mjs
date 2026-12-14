import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261214040000_whatsapp_customer_notification_outbox.sql", import.meta.url), "utf8");
assert.match(migration, /whatsapp_customer_notification_outbox/);
assert.match(migration, /UNIQUE \(source_table, source_event_id\)/);
assert.match(migration, /orders_enqueue_whatsapp_status_notification/);
assert.match(migration, /whatsapp_fulfillment_events_enqueue_customer_notification/);
assert.match(migration, /awaiting_meta_template_or_service_window/);
assert.match(migration, /REVOKE ALL ON TABLE private\.whatsapp_customer_notification_outbox FROM PUBLIC, anon, authenticated/);
assert.match(migration, /GRANT SELECT, INSERT, UPDATE ON TABLE private\.whatsapp_customer_notification_outbox TO service_role/);
assert.match(migration, /SET search_path = ''/);
assert.match(migration, /WhatsApp consent, service-window\/template eligibility and Meta configuration are verified/);
assert.doesNotMatch(migration, /net\.http_post|fetch\(|sendShopText|access_token|courier_phone|customer_phone/i);
console.log("KhanWHSP customer notification outbox checks passed.");
