import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213175000_whatsapp_product_image_in_chat.sql", import.meta.url), "utf8");
const prefixFix = await readFile(new URL("../supabase/migrations/20261213175100_whatsapp_product_image_url_prefix_fix.sql", import.meta.url), "utf8");
const pendingQueryFix = await readFile(new URL("../supabase/migrations/20261213175200_whatsapp_product_image_pending_query_fix.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const docs = await readFile(new URL("../docs/WHATSAPP-STORE-MANAGER.md", import.meta.url), "utf8");

for (const token of [
  "private.whatsapp_product_image_sessions",
  "whatsapp_manager_pending_product_image",
  "whatsapp_manager_complete_product_image",
  "image/jpeg",
  "image/png",
  "image/webp",
  "5242880",
  "image_upload_available",
]) assert.ok(migration.includes(token), `Product image migration missing: ${token}`);

assert.ok(prefixFix.includes("left(p_public_url,81)"), "Public image URL prefix validation missing");
assert.ok(pendingQueryFix.includes("s.expires_at<=now()"), "Image session expiry query must qualify the output column name");
assert.match(webhook, /async function handleAssistantProductImage/);
assert.match(webhook, /whatsapp_manager_pending_product_image/);
assert.match(webhook, /whatsapp_manager_complete_product_image/);
assert.match(webhook, /admin\.storage\.from\("product-images"\)\.upload/);
assert.match(webhook, /message\.type==="image"/);
assert.match(webhook, /mediaUrl\.hostname === "lookaside\.fbsbx\.com"/);
assert.ok(docs.includes("## WhatsApp product photo upload"), "Product image documentation missing");

console.log("WhatsApp product image upload contract checks passed.");
