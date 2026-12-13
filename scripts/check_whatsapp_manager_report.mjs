import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
assert.match(source, /whatsapp_manager_business_report/);
assert.match(source, /RIPOTI YA BIASHARA/);
assert.match(source, /RIPOTI — takwimu za oda, malipo na madeni/);
assert.match(source, /report\.paid_total/);
assert.match(source, /report\.credit_outstanding/);
assert.match(source, /Permission denied/);
console.log("WhatsApp seven-day business report checks passed.");
