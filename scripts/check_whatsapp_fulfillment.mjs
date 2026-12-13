import { readFileSync } from "node:fs";
import assert from "node:assert/strict";

const webhook = readFileSync("supabase/functions/whatsapp-webhook/index.ts", "utf8");
const migration = readFileSync("supabase/migrations/20261213163836_whatsapp_delivery_fulfillment_engine.sql", "utf8");
const trackingMigration = readFileSync("supabase/migrations/20261213164157_whatsapp_customer_delivery_tracking.sql", "utf8");
const courierMigration = readFileSync("supabase/migrations/20261213164918_whatsapp_courier_network_engine.sql", "utf8");
const constraintFix = readFileSync("supabase/migrations/20261213164848_whatsapp_fulfillment_confirmation_constraint_fix.sql", "utf8");
const courierIdentityFix = readFileSync("supabase/migrations/20261213164928_preserve_fulfillment_courier_identity.sql", "utf8");
const docs = readFileSync("docs/WHATSAPP-STORE-MANAGER.md", "utf8");

for (const token of [
  "whatsapp_manager_prepare_fulfillment",
  "whatsapp_manager_confirm_fulfillment",
  "whatsapp_customer_delivery_tracking",
  "whatsapp_courier_register",
  "whatsapp_courier_jobs",
  "whatsapp_courier_accept_job",
  "whatsapp_courier_update_status",
  "DELIVERY",
  "preparing",
  "ready_for_pickup",
  "assigned",
  "picked_up",
  "in_transit",
  "delivered",
  "failed",
  "returned",
  "confirmationHash",
]) assert.ok(webhook.includes(token), `Webhook missing delivery contract: ${token}`);

for (const token of [
  "private.whatsapp_order_fulfillments",
  "private.whatsapp_fulfillment_events",
  "enable row level security",
  "append-only",
  "revoke all on function public.whatsapp_manager_prepare_fulfillment",
  "grant execute on function public.whatsapp_manager_confirm_fulfillment(text,text) to service_role",
  "update_fulfillment",
]) assert.ok(migration.toLowerCase().includes(token.toLowerCase()), `Migration missing security/lifecycle contract: ${token}`);

assert.ok(trackingMigration.includes("whatsapp_customer_delivery_tracking"), "Customer delivery tracking RPC missing");
assert.ok(courierMigration.includes("courier_sender_hash"), "Courier assignment identity missing");
assert.ok(courierMigration.includes("Courier delivery transition not allowed"), "Courier transition guard missing");
assert.ok(courierMigration.includes("whatsapp_manager_prepare_fulfillment_v2"), "Registered courier assignment RPC missing");
assert.ok(constraintFix.includes("'update_fulfillment'"), "Fulfillment confirmation action type missing");
assert.ok(courierIdentityFix.includes("coalesce(nullif(new.action_payload->>"), "Courier identity preservation trigger missing");
assert.ok(webhook.includes("COURIER\\s+JIUNGE"), "Courier self-registration command missing");
assert.ok(docs.includes("## WhatsApp delivery and fulfillment"), "Delivery documentation missing");
assert.ok(docs.includes("not_started → preparing"), "Delivery transition documentation missing");
console.log("WhatsApp delivery fulfillment contract checks passed.");
