import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213173000_whatsapp_shop_profile_management.sql", import.meta.url), "utf8");
const ownerGuard = await readFile(new URL("../supabase/migrations/20261213173100_whatsapp_shop_profile_currency_owner_guard.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const docs = await readFile(new URL("../docs/WHATSAPP-STORE-MANAGER.md", import.meta.url), "utf8");

for (const token of [
  "update_shop_profile",
  "whatsapp_manager_shop_profile",
  "whatsapp_manager_prepare_shop_profile",
  "whatsapp_manager_confirm_shop_profile",
  "Unsupported shop profile field",
  "Unsupported currency",
  "grant execute on function public.whatsapp_manager_confirm_shop_profile(text,text) to service_role",
]) assert.ok(migration.includes(token), `Shop profile migration missing: ${token}`);

assert.ok(ownerGuard.includes("Only shop owner can change currency"), "Currency owner-only guard missing");
assert.match(webhook, /BADILI\\s\+DUKA/);
assert.match(webhook, /whatsapp_manager_shop_profile/);
assert.match(webhook, /whatsapp_manager_prepare_shop_profile/);
assert.match(webhook, /whatsapp_manager_confirm_shop_profile/);
assert.match(webhook, /THIBITISHA MABADILIKO YA DUKA/);
assert.ok(docs.includes("## WhatsApp shop profile management"), "Shop profile docs missing");

console.log("WhatsApp shop profile contract checks passed.");
