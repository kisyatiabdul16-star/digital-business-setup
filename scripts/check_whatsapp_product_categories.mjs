import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213175500_whatsapp_product_category_management.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const docs = await readFile(new URL("../docs/WHATSAPP-STORE-MANAGER.md", import.meta.url), "utf8");

for (const token of [
  "shop_categories_shop_name_ci_unique_idx",
  "whatsapp_manager_categories",
  "whatsapp_manager_create_category",
  "whatsapp_manager_prepare_product_category",
  "whatsapp_manager_confirm_product_category",
  "update_product_category",
  "Category not found",
]) assert.ok(migration.includes(token), `Category migration missing: ${token}`);

assert.match(webhook, /MAKUNDI/);
assert.match(webhook, /ONGEZA\\s\+KUNDI/);
assert.match(webhook, /WEKA\\s\+KUNDI/);
assert.match(webhook, /whatsapp_manager_confirm_product_category/);
assert.ok(docs.includes("## WhatsApp product categories"), "Product category docs missing");

console.log("WhatsApp product category contract checks passed.");
