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
