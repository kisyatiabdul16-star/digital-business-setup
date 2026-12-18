ALTER TABLE private.order_fulfillment_item_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.order_fulfillment_item_events FROM PUBLIC, anon, authenticated;
