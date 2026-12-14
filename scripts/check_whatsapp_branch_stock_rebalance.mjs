import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261214093000_whatsapp_branch_stock_rebalance_snapshot.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const guide = await readFile(new URL("../docs/WHATSAPP-BRANCH-PROCUREMENT.md", import.meta.url), "utf8");

assert.match(migration, /whatsapp_branch_stock_rebalance_snapshot/);
assert.match(migration, /operator_role in \('owner','manager'\)/i);
assert.match(migration, /converted_purchase_order_id is null/i);
assert.match(migration, /inventory_balances/);
assert.match(migration, /rows between unbounded preceding and 1 preceding/i);
assert.match(migration, /revoke all on function .* from public/i);
assert.match(migration, /grant execute .* to service_role/i);
assert.match(webhook, /OMBI\\s\+UGAVI/);
assert.match(webhook, /whatsapp_branch_stock_rebalance_snapshot/);
assert.match(webhook, /OMBI UGAVI — mapendekezo/);
assert.match(guide, /OMBI UGAVI/);
assert.match(guide, /does not create a stock transfer/);
console.log("WhatsApp branch stock rebalance checks passed.");
