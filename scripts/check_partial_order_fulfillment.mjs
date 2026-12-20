import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const orders = await readFile(new URL("../orders.html", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const progressMigration = await readFile(new URL("../supabase/migrations/20261218144000_add_seller_order_fulfillment_progress_snapshot.sql", import.meta.url), "utf8");
const dispatchMigration = await readFile(new URL("../supabase/migrations/20261218143000_add_partial_order_fulfillment_dispatch_ledger.sql", import.meta.url), "utf8");
const hardeningMigration = await readFile(new URL("../supabase/migrations/20261218150000_harden_partial_fulfillment_completion.sql", import.meta.url), "utf8");
const exceptionMigration = await readFile(new URL("../supabase/migrations/20261220170000_atomic_order_fulfillment_exceptions.sql", import.meta.url), "utf8");
const whatsappDispatchMigration = await readFile(new URL("../supabase/migrations/20261218153000_add_whatsapp_partial_order_dispatch.sql", import.meta.url), "utf8");
const has = (source, fragment, label) => assert.ok(source.includes(fragment), label || ("Missing: " + fragment));

for (const item of [
  'seller_order_fulfillment_progress',
  'seller_record_order_fulfillment_dispatch',
  'data-fulfillment',
  'data-qty',
  'quantity_dispatched',
  'quantity_damaged',
  'quantity_lost',
  'quantity_damaged:0',
  'quantity_lost:0',
  'crypto.randomUUID()',
  'renderFulfillment(o,card)',
]) has(orders, item, "Seller order UI missing partial fulfillment contract: " + item);

for (const item of [
  'inventory_tracked',
  'quantity_remaining',
  'quantity_dispatched',
  'quantity_damaged',
  'quantity_lost',
  'auth.uid() IS NULL',
  's.owner_id=auth.uid()',
]) has(progressMigration, item, "Progress snapshot migration missing: " + item);

for (const item of [
  'order_fulfillment_item_events',
  'sale_commit',
  'quantity_damaged',
  'quantity_lost',
  'request_id',
 ]) has(dispatchMigration, item, "Dispatch ledger migration missing: " + item);
for (const item of [
  'p_items IS NULL',
  'Duplicate order_item_id',
  'Undispatched remainder released',
]) has(hardeningMigration, item, "Partial fulfillment hardening migration missing: " + item);

for (const item of [
  "whatsapp_manager_prepare_partial_dispatch",
  "whatsapp_manager_confirm_partial_dispatch",
  "whatsapp_manager_apply_partial_dispatch",
  "Service role required",
  "operator_role in ('owner','manager')",
  "good units only",
  "quantity_damaged",
  "quantity_lost",
  "whatsapp_command_audit",
]) has(whatsappDispatchMigration, item, "WhatsApp partial dispatch migration missing: " + item);

has(webhook, "whatsapp_manager_prepare_partial_dispatch", "WhatsApp command must prepare partial dispatch.");
has(webhook, "whatsapp_manager_confirm_partial_dispatch", "WhatsApp command must confirm partial dispatch.");

for (const item of [
  "apply_order_fulfillment_exception",
  "seller_record_order_fulfillment_exception",
  "whatsapp_manager_prepare_fulfillment_exception",
  "whatsapp_manager_confirm_fulfillment_exception",
  "whatsapp_manager_apply_fulfillment_exception",
  "order_fulfillment_exception_requests",
  "FOR UPDATE",
  "full single-currency confirmed FIFO cost coverage",
  "SET CONSTRAINTS inventory_cost_events_post_adjustment_writeoff_journal IMMEDIATE",
  "exception_journal_mismatch",
  "exception_valuation_mismatch",
  "delivery_exception",
  "Partial dispatch accepts good units only",
]) has(exceptionMigration, item, "Atomic fulfillment exception migration missing: " + item);

has(webhook, "UHARIBIFU ODA", "WhatsApp command must prepare damaged/lost exceptions.");
has(webhook, "whatsapp_manager_prepare_fulfillment_exception", "WhatsApp exception command must require confirmation.");
has(webhook, "whatsapp_manager_confirm_fulfillment_exception", "WhatsApp exception command must confirm atomically.");

has(webhook, "TUMA ODA", "WhatsApp command must support partial order dispatch.");
has(webhook, "WHSP YAKO NDIO DUKA LAKO", "WhatsApp menu must show the official Swahili slogan.");
has(webhook, "YOUR WHSP IS YOUR STORE", "WhatsApp menu must show the English slogan.");
console.log("Partial order fulfillment UI, inventory ledger and WHSP brand contract checks passed.");
