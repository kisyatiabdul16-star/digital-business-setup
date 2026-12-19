import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const source = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
assert.match(source, /whatsapp_manager_business_report/);
assert.match(source, /RIPOTI YA BIASHARA/);
assert.match(source, /RIPOTI — takwimu za oda na shughuli za siku 7 zilizopita/);
assert.match(source, /report\.fulfilled_sales_value/);
assert.ok(!source.includes("report.credit_outstanding"), "Customer debt must not appear in business reports.");
assert.match(source, /Permission denied/);
assert.ok(!source.includes("report.paid_total") && !source.includes("report.unpaid_total"));
console.log("WhatsApp seven-day completed-order business report checks passed.");
