import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261218131248_remove_payment_dependencies_from_order_analytics_and_cogs.sql", import.meta.url), "utf8");
const foundation = await readFile(new URL("../supabase/migrations/20261214130000_whatsapp_loyalty_points_v1.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
assert.match(migration,/whatsapp_loyalty_customer_statement/);
assert.match(migration,/whatsapp_loyalty_ledger/);
assert.match(foundation,/UNIQUE \(shop_id, order_id, entry_type\)/);
assert.match(migration,/AND o\.status='completed'/);
assert.doesNotMatch(migration,/payment_status|paid and verified/);
assert.match(migration,/Pointi za oda iliyokamilishwa/);
assert.match(webhook,/POINTI ZANGU/);
assert.match(webhook,/whatsapp_loyalty_customer_statement/);
assert.match(webhook,/Points are awarded for completed orders/);
assert.doesNotMatch(webhook,/paid and verified orders|oda yako kulipwa na kuthibitishwa/);
console.log("Khan Digital completed-order loyalty checks passed.");
