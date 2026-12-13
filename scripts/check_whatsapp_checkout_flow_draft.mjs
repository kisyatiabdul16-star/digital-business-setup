import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const flow = JSON.parse(await readFile(new URL("../whatsapp-flows/checkout-details.draft.json", import.meta.url), "utf8"));
assert.equal(flow.version, "7.3");
assert.equal(flow.screens.length, 1);
const screen = flow.screens[0];
assert.equal(screen.id, "CHECKOUT_DETAILS");
assert.equal(screen.terminal, true);
const form = screen.layout.children.find((item) => item.type === "Form");
assert.ok(form, "Checkout form missing");
const fields = new Map(form.children.filter((item) => item.name).map((item) => [item.name, item]));
for (const name of ["customer_name", "delivery_area", "delivery_address", "delivery_note", "payment_preference"]) {
  assert.ok(fields.has(name), `Missing checkout field: ${name}`);
}
assert.equal(fields.get("customer_name").required, true);
assert.equal(fields.get("delivery_area").required, true);
assert.equal(fields.get("delivery_address").required, true);
assert.equal(fields.get("payment_preference").required, true);
assert.deepEqual(fields.get("payment_preference")["data-source"].map((item) => item.id), [
  "mobile_money_prompt",
  "cash_on_delivery",
]);
const footer = form.children.find((item) => item.type === "Footer");
assert.equal(footer["on-click-action"].name, "complete");
const inputDefinitions = form.children.filter((item) => item.name).map((item) => ({ name: item.name, label: item.label || "" }));
assert.ok(inputDefinitions.every((item) => !/(pin|otp|password)/i.test(item.name + " " + item.label)),
  "Sensitive authentication fields must never be collected");
console.log("KhanWHSP checkout Flow draft contract checks passed.");
