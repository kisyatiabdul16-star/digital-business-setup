import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
assert.match(source, /whatsapp_customer_credit_statement/);
assert.match(source, /customer-credit:/);
assert.match(source, /KHAN_MY_CREDIT/);
assert.match(source, /DENI LANGU/);
assert.match(source, /statement\.outstanding/);
assert.match(source, /statement\.entries/);
assert.match(source, /p_phone_number_id: phoneNumberId/);
assert.match(source, /p_customer_phone_hash: customerPhoneHash/);
console.log("WhatsApp customer self-service credit statement checks passed.");
