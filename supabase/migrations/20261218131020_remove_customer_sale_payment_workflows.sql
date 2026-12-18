-- Disable customer-to-merchant sale payment workflows. Historical rows are preserved.
REVOKE ALL ON FUNCTION public.whatsapp_complete_checkout_flow(text,text,text,text,text,text,text,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_create_order_payment_intent(text,text,text,uuid,text,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_record_order_cash_collection(text,text,numeric,uuid,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_record_order_payment_result(text,text,text,numeric,text,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_customer_credit_cash_payment(text,text,numeric,uuid,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.finance_request_refund(uuid,uuid,uuid,text,numeric,text,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.finance_approve_refund(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_payment_reconciliation_snapshot(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_payment_recovery_queue(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.seller_verified_payment_trend(uuid) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION private.guard_order_completion_requires_verified_payment()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION private.seller_update_order_status_impl(p_order_id uuid, p_new_status text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_current_status text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_order_id IS NULL OR p_new_status IS NULL
     OR p_new_status NOT IN ('confirmed','completed','cancelled') THEN
    RAISE EXCEPTION 'Invalid order status';
  END IF;

  SELECT o.status INTO v_current_status
  FROM public.orders o
  INNER JOIN public.shops s ON s.id=o.shop_id
  WHERE o.id=p_order_id AND s.owner_id=auth.uid()
  FOR UPDATE OF o;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order not found or access denied';
  END IF;

  IF v_current_status=p_new_status THEN
    RETURN TRUE;
  END IF;

  IF NOT (
    (v_current_status='pending' AND p_new_status IN ('confirmed','cancelled'))
    OR
    (v_current_status='confirmed' AND p_new_status IN ('completed','cancelled'))
  ) THEN
    RAISE EXCEPTION 'Order status transition not allowed';
  END IF;

  UPDATE public.orders SET status=p_new_status WHERE id=p_order_id;
  RETURN TRUE;
END;
$function$;