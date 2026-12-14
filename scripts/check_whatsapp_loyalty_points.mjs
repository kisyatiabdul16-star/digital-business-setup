import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261214130000_whatsapp_loyalty_points_v1.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
assert.match(migration, /whatsapp_loyalty_settings/);
assert.match(migration, /whatsapp_loyalty_ledger/);
assert.match(migration, /UNIQUE \(shop_id, order_id, entry_type\)/);
assert.match(migration, /payment_status='paid'/);
assert.match(migration, /status<>'cancelled'/);
assert.match(migration, /SECURITY DEFINER/);
assert.match(migration, /SET search_path = ''/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_loyalty_customer_statement\(uuid,text,text\) FROM PUBLIC,anon,authenticated/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_loyalty_customer_statement\(uuid,text,text\) TO service_role/);
assert.match(webhook, /POINTI ZANGU/);
assert.match(webhook, /whatsapp_loyalty_customer_statement/);
assert.match(webhook, /customer-credit:/);
console.log("KhanWHSP loyalty ledger and WhatsApp customer points checks passed.");
