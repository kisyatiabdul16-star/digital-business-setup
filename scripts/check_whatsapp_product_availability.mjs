import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213174000_whatsapp_product_availability_controls.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const docs = await readFile(new URL("../docs/WHATSAPP-STORE-MANAGER.md", import.meta.url), "utf8");

for (const token of [
  "update_product_availability",
  "whatsapp_manager_prepare_product_availability",
  "whatsapp_manager_confirm_product_availability",
  "Product not found",
  "product_changed",
  "grant execute on function public.whatsapp_manager_confirm_product_availability(text,text) to service_role",
]) assert.ok(migration.includes(token), `Product availability migration missing: ${token}`);

assert.match(webhook, /FICHA|WEKA/);
assert.match(webhook, /whatsapp_manager_prepare_product_availability/);
assert.match(webhook, /whatsapp_manager_confirm_product_availability/);
assert.match(webhook, /triggerCatalogSync\(operator\.shop_id\)/);
assert.ok(docs.includes("## WhatsApp product availability controls"), "Product availability docs missing");

console.log("WhatsApp product availability contract checks passed.");
