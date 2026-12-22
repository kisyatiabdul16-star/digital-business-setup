-- Reassert least-privilege grants for seller fulfillment exception RPCs.
-- The production schema snapshot exposed broader effective EXECUTE privileges
-- than the historical migration's intended ACL. This forward migration
-- normalizes the live contract without changing function behavior.

REVOKE ALL ON FUNCTION public.seller_prepare_order_fulfillment_exception(uuid,uuid,jsonb,text,text)
  FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.seller_confirm_order_fulfillment_exception(uuid,text)
  FROM PUBLIC, anon, service_role;

GRANT EXECUTE ON FUNCTION public.seller_prepare_order_fulfillment_exception(uuid,uuid,jsonb,text,text)
  TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_confirm_order_fulfillment_exception(uuid,text)
  TO authenticated;

-- The production snapshot also retained PostgreSQL's default PUBLIC EXECUTE
-- on the delivery-exception internals and WhatsApp wrappers. Reassert the
-- intended boundary explicitly in this forward migration.
REVOKE ALL ON FUNCTION private.validate_order_fulfillment_exception_request(uuid,uuid,jsonb)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.assert_inventory_writeoff_cost_coverage(uuid,uuid,uuid,uuid,bigint,text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.apply_order_fulfillment_exception(uuid,uuid,uuid,jsonb,text,uuid,text,text)
  FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.whatsapp_manager_prepare_delivery_exception(text,text,jsonb,text,text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_confirm_delivery_exception(text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_prepare_delivery_exception(text,text,jsonb,text,text)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_confirm_delivery_exception(text,text)
  TO service_role;

-- The reconciliation view contains internal stock/cost reconciliation data.
-- It must not inherit PostgreSQL's default PUBLIC read access.
REVOKE ALL ON TABLE private.order_fulfillment_reconciliation
  FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE private.order_fulfillment_reconciliation
  TO service_role;
