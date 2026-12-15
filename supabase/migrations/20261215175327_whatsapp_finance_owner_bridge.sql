-- Secure owner-only finance bridge for the merchant's own WhatsApp number.
-- Edge Functions call these RPCs with service_role; the sender hash, not a
-- caller-supplied shop_id, determines the active owner and shop.

CREATE OR REPLACE FUNCTION private.whatsapp_finance_owner_context(p_sender_hash text)
RETURNS TABLE(shop_id uuid, owner_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF nullif(btrim(p_sender_hash), '') IS NULL THEN
    RAISE EXCEPTION 'WhatsApp sender is not linked to an owner account';
  END IF;

  RETURN QUERY
  SELECT s.id, s.owner_id
  FROM private.whatsapp_merchant_operators AS o
  JOIN public.shops AS s ON s.id = o.shop_id
  WHERE o.sender_hash = p_sender_hash
    AND o.status = 'active'
    AND o.operator_role = 'owner'
    AND o.user_id = s.owner_id
    AND s.status = 'active'
  ORDER BY o.linked_at DESC
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active owner WhatsApp connection required';
  END IF;
END;
$$;

-- Internal helper: callable only by the owning database role through wrappers.
REVOKE ALL ON FUNCTION private.whatsapp_finance_owner_context(text)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_finance_workspace(p_sender_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_shop_id uuid;
  v_owner_id uuid;
  v_previous_sub text;
  v_result jsonb;
BEGIN
  SELECT c.shop_id, c.owner_id
    INTO v_shop_id, v_owner_id
  FROM private.whatsapp_finance_owner_context(p_sender_hash) AS c;

  v_previous_sub := current_setting('request.jwt.claim.sub', true);
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);

  BEGIN
    v_result := private.finance_workspace_snapshot_impl(v_shop_id);
    PERFORM set_config('request.jwt.claim.sub', coalesce(v_previous_sub, ''), true);
    RETURN v_result;
  EXCEPTION WHEN OTHERS THEN
    PERFORM set_config('request.jwt.claim.sub', coalesce(v_previous_sub, ''), true);
    RAISE;
  END;
END;
$$;

REVOKE ALL ON FUNCTION public.whatsapp_finance_workspace(text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_finance_workspace(text) TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_finance_report(
  p_sender_hash text,
  p_from date,
  p_to date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_shop_id uuid;
  v_owner_id uuid;
  v_previous_sub text;
  v_result jsonb;
BEGIN
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN
    RAISE EXCEPTION 'Invalid report period';
  END IF;

  SELECT c.shop_id, c.owner_id
    INTO v_shop_id, v_owner_id
  FROM private.whatsapp_finance_owner_context(p_sender_hash) AS c;

  v_previous_sub := current_setting('request.jwt.claim.sub', true);
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);

  BEGIN
    v_result := private.finance_report_snapshot_impl(v_shop_id, p_from, p_to);
    PERFORM set_config('request.jwt.claim.sub', coalesce(v_previous_sub, ''), true);
    RETURN v_result;
  EXCEPTION WHEN OTHERS THEN
    PERFORM set_config('request.jwt.claim.sub', coalesce(v_previous_sub, ''), true);
    RAISE;
  END;
END;
$$;

REVOKE ALL ON FUNCTION public.whatsapp_finance_report(text, date, date)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_finance_report(text, date, date) TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_finance_record_expense(
  p_sender_hash text,
  p_request_id uuid,
  p_expense_reference text,
  p_amount numeric,
  p_description text,
  p_expense_date date,
  p_currency text,
  p_category_id uuid,
  p_payee text,
  p_payment_method text,
  p_payment_reference text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_shop_id uuid;
  v_owner_id uuid;
  v_previous_sub text;
  v_result jsonb;
BEGIN
  SELECT c.shop_id, c.owner_id
    INTO v_shop_id, v_owner_id
  FROM private.whatsapp_finance_owner_context(p_sender_hash) AS c;

  v_previous_sub := current_setting('request.jwt.claim.sub', true);
  PERFORM set_config('request.jwt.claim.sub', v_owner_id::text, true);

  BEGIN
    v_result := private.finance_record_expense_impl(
      v_shop_id,
      p_request_id,
      p_expense_reference,
      p_amount,
      p_description,
      p_expense_date,
      p_currency,
      p_category_id,
      p_payee,
      p_payment_method,
      p_payment_reference
    );
    PERFORM set_config('request.jwt.claim.sub', coalesce(v_previous_sub, ''), true);
    RETURN v_result;
  EXCEPTION WHEN OTHERS THEN
    PERFORM set_config('request.jwt.claim.sub', coalesce(v_previous_sub, ''), true);
    RAISE;
  END;
END;
$$;

REVOKE ALL ON FUNCTION public.whatsapp_finance_record_expense(
  text, uuid, text, numeric, text, date, text, uuid, text, text, text
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_finance_record_expense(
  text, uuid, text, numeric, text, date, text, uuid, text, text, text
) TO service_role;
