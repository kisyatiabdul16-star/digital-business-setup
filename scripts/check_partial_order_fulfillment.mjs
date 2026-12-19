import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const orders = await readFile(new URL("../orders.html", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const progressMigration = await readFile(new URL("../supabase/migrations/20261218144000_add_seller_order_fulfillment_progress_snapshot.sql", import.meta.url), "utf8");
const dispatchMigration = await readFile(new URL("../supabase/migrations/20261218143000_add_partial_order_fulfillment_dispatch_ledger.sql", import.meta.url), "utf8");
const hardeningMigration = await readFile(new URL("../supabase/migrations/20261218150000_harden_partial_fulfillment_completion.sql", import.meta.url), "utf8");
const whatsappDispatchMigration = await readFile(new URL("../supabase/migrations/20261218153000_add_whatsapp_partial_order_dispatch.sql", import.meta.url), "utf8");
const idempotencyMigration = await readFile(new URL("../supabase/migrations/20261219140000_bind_fulfillment_idempotency_to_payload.sql", import.meta.url), "utf8");
const fulfillmentIndexesMigration = await readFile(new URL("../supabase/migrations/20261219150000_index_fulfillment_event_foreign_keys.sql", import.meta.url), "utf8");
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

for (const item of [
  "assert_fulfillment_request_payload",
  "pg_advisory_xact_lock",
  "hashtextextended",
  "request_id_payload_mismatch",
  "quantity_dispatched",
  "quantity_damaged",
  "quantity_lost",
  "event_type",
  "ORDER BY e.order_item_id",
  "TO postgres, service_role",
  "seller_record_order_fulfillment_dispatch",
  "whatsapp_manager_apply_partial_dispatch",
]) has(idempotencyMigration, item, "Payload-bound idempotency migration missing: " + item);

for (const item of [
  "order_fulfillment_item_events_order_fk_idx",
  "ON private.order_fulfillment_item_events (order_id)",
  "order_fulfillment_item_events_order_item_fk_idx",
  "ON private.order_fulfillment_item_events (order_item_id)",
]) has(fulfillmentIndexesMigration, item, "Fulfillment foreign-key index migration missing: " + item);


const whatsappApplyStart = idempotencyMigration.indexOf("CREATE OR REPLACE FUNCTION public.whatsapp_manager_apply_partial_dispatch");
const whatsappApply = idempotencyMigration.slice(whatsappApplyStart);
assert.ok(
  whatsappApply.indexOf("assert_fulfillment_request_payload") <
    whatsappApply.indexOf("Only confirmed orders can be dispatched in parts"),
  "WhatsApp retries with an identical payload must be recognized before checking the current order status."
);

has(webhook, "whatsapp_manager_prepare_partial_dispatch", "WhatsApp command must prepare partial dispatch.");
has(webhook, "whatsapp_manager_confirm_partial_dispatch", "WhatsApp command must confirm partial dispatch.");
has(webhook, "TUMA ODA", "WhatsApp command must support partial order dispatch.");
has(webhook, "WHSP YAKO NDIO DUKA LAKO", "WhatsApp menu must show the official Swahili slogan.");
has(webhook, "YOUR WHSP IS YOUR STORE", "WhatsApp menu must show the English slogan.");
console.log("Partial order fulfillment UI, inventory ledger and WHSP brand contract checks passed.");
