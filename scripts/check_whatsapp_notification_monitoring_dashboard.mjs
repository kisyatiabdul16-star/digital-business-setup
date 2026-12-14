import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const fn = await readFile(new URL("../supabase/functions/whatsapp-notification-status/index.ts", import.meta.url), "utf8");
const page = await readFile(new URL("../whatsapp-manager.html", import.meta.url), "utf8");

// Require a verified Supabase user before resolving that user's own shop.
assert.match(fn, /auth\\.getUser\\(bearer\\)/);
assert.match(fn, /whatsapp_owner_link_status/);
assert.match(fn, /p_owner_id:\\s*authData\\.user\\.id/);
assert.match(fn, /const shopId = ownerStatus\\?\\.shop_id/);
assert.match(fn, /p_shop_id:\\s*shopId/);
assert.match(fn, /whatsapp_notification_delivery_snapshot/);

// Keep the owner-scoped shop lookup server-side; never accept a shop ID from the browser.
assert.doesNotMatch(fn, /request\\.json\\(\\)[\\s\\S]{0,500}p_shop_id/);
assert.match(fn, /APP_ORIGIN/);
assert.match(fn, /Access-Control-Allow-Origin/);
assert.match(fn, /Cache-Control.*no-store/);
assert.doesNotMatch(fn, /customer_phone|sender_hash|access_token/);

assert.match(page, /notificationMonitoring/);
assert.match(page, /whatsapp-notification-status/);
assert.match(page, /ambiguous_send_review/);

console.log("KhanWHSP owner-scoped notification monitoring dashboard checks passed.");
