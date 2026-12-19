-- Cover the fulfillment ledger's order and order-item foreign keys.
-- The existing (shop_id, order_id, created_at) index is not a covering
-- index for FK checks that probe order_id without shop_id.
CREATE INDEX IF NOT EXISTS order_fulfillment_item_events_order_fk_idx
  ON private.order_fulfillment_item_events (order_id);

CREATE INDEX IF NOT EXISTS order_fulfillment_item_events_order_item_fk_idx
  ON private.order_fulfillment_item_events (order_item_id);
