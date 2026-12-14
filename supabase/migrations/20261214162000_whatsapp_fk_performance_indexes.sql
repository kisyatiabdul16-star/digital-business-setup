-- Cover foreign-key lookup columns identified by the Supabase performance advisor.
-- These indexes support parent-row updates/deletes and common shop-scoped lookups.

CREATE INDEX IF NOT EXISTS whatsapp_checkout_flow_sessions_shop_fk_idx
  ON private.whatsapp_checkout_flow_sessions (shop_id);

CREATE INDEX IF NOT EXISTS whatsapp_customer_notification_outbox_order_fk_idx
  ON private.whatsapp_customer_notification_outbox (order_id);

CREATE INDEX IF NOT EXISTS whatsapp_customer_notification_outbox_shop_fk_idx
  ON private.whatsapp_customer_notification_outbox (shop_id);

CREATE INDEX IF NOT EXISTS whatsapp_loyalty_ledger_order_fk_idx
  ON private.whatsapp_loyalty_ledger (order_id);

CREATE INDEX IF NOT EXISTS whatsapp_purchase_order_items_product_fk_idx
  ON private.whatsapp_purchase_order_items (product_id);

CREATE INDEX IF NOT EXISTS whatsapp_purchase_orders_destination_location_fk_idx
  ON private.whatsapp_purchase_orders (shop_id, destination_location_id);

CREATE INDEX IF NOT EXISTS whatsapp_purchase_orders_shop_supplier_fk_idx
  ON private.whatsapp_purchase_orders (shop_id, supplier_id);

CREATE INDEX IF NOT EXISTS whatsapp_purchase_receipts_location_fk_idx
  ON private.whatsapp_purchase_receipts (location_id);

CREATE INDEX IF NOT EXISTS whatsapp_purchase_receipts_purchase_order_item_fk_idx
  ON private.whatsapp_purchase_receipts (purchase_order_item_id);
