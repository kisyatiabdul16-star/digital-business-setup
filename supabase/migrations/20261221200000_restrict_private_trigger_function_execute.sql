-- Restrict direct EXECUTE on SECURITY DEFINER trigger helpers.
-- Existing triggers keep their stored function OIDs and must continue to fire;
-- the isolated regression test verifies that behavior after the ACL change.

REVOKE ALL PRIVILEGES ON FUNCTION private.enqueue_whatsapp_order_status_notification()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION private.enqueue_whatsapp_delivery_status_notification()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION private.ensure_inventory_default_location()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION private.queue_whatsapp_inventory_catalog_change()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION private.queue_whatsapp_product_catalog_change()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION private.queue_whatsapp_variant_catalog_change()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION private.queue_whatsapp_variant_inventory_catalog_change()
  FROM PUBLIC, anon, authenticated;
