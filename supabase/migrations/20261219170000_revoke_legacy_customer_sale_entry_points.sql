-- Revoke obsolete customer-sale credit and checkout entry points.
-- Historical credit/payment records are intentionally preserved.
-- Supplier invoice payments, supplier credit notes, payroll and business expenses are untouched.

REVOKE ALL ON FUNCTION public.whatsapp_customer_credit_add(text,text,text,text,text,numeric,uuid,text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_customer_credit_summary(text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_customer_credit_statement(text,text)
  FROM PUBLIC, anon, authenticated, service_role;

-- Checkout Flow sessions only supported the retired COD/mobile-money sale-payment journey.
REVOKE ALL ON FUNCTION public.whatsapp_create_checkout_flow_session(text,text,uuid)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_expire_checkout_flow_session(text,text,text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.whatsapp_set_shop_checkout_flow_id(text,text)
  FROM PUBLIC, anon, authenticated, service_role;

-- These private refund implementations are no longer reachable through public wrappers.
-- Keep private refund data and event history intact.
REVOKE ALL ON FUNCTION private.finance_request_refund_impl(uuid,uuid,uuid,text,numeric,text,text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.finance_approve_refund_impl(uuid,uuid)
  FROM PUBLIC, anon, authenticated, service_role;
