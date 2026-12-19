-- Defense in depth: bind supplier-claim RPCs to the active WhatsApp owner/manager.
-- Legacy implementations remain private to this migration's SECURITY DEFINER wrappers.
CREATE OR REPLACE FUNCTION public.whatsapp_open_supplier_claim_authorized(
 p_sender_hash text,p_order_reference text,p_product_name text,p_quantity bigint,p_claim_reason text,p_request_id uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_context record;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'Invalid WhatsApp sender context'; END IF;
 SELECT * INTO v_context FROM public.whatsapp_manager_context(p_sender_hash) c LIMIT 1;
 IF v_context.shop_id IS NULL OR COALESCE(v_context.operator_role,'') NOT IN ('owner','manager') THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 RETURN public.whatsapp_open_supplier_claim(v_context.shop_id,p_order_reference,p_product_name,p_quantity,p_claim_reason,p_request_id,v_context.user_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_respond_supplier_claim_authorized(
 p_sender_hash text,p_claim_reference text,p_supplier_accepted boolean,p_resolution_method text,p_note text,p_request_id uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_context record;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'Invalid WhatsApp sender context'; END IF;
 SELECT * INTO v_context FROM public.whatsapp_manager_context(p_sender_hash) c LIMIT 1;
 IF v_context.shop_id IS NULL OR COALESCE(v_context.operator_role,'') NOT IN ('owner','manager') THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 RETURN public.whatsapp_respond_supplier_claim(v_context.shop_id,p_claim_reference,p_supplier_accepted,p_resolution_method,p_note,p_request_id,v_context.user_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_settle_supplier_claim_authorized(
 p_sender_hash text,p_claim_reference text,p_settlement_note text,p_request_id uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_context record;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'Invalid WhatsApp sender context'; END IF;
 SELECT * INTO v_context FROM public.whatsapp_manager_context(p_sender_hash) c LIMIT 1;
 IF v_context.shop_id IS NULL OR COALESCE(v_context.operator_role,'') NOT IN ('owner','manager') THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 RETURN public.whatsapp_settle_supplier_claim(v_context.shop_id,p_claim_reference,p_settlement_note,p_request_id,v_context.user_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_supplier_claim_snapshot_authorized(
 p_sender_hash text
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_context record;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'Invalid WhatsApp sender context'; END IF;
 SELECT * INTO v_context FROM public.whatsapp_manager_context(p_sender_hash) c LIMIT 1;
 IF v_context.shop_id IS NULL OR COALESCE(v_context.operator_role,'') NOT IN ('owner','manager') THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 RETURN public.whatsapp_supplier_claim_snapshot(v_context.shop_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_return_supplier_claim_goods_authorized(
 p_sender_hash text,p_claim_reference text,p_quantity bigint,p_note text,p_request_id uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_context record;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'Invalid WhatsApp sender context'; END IF;
 SELECT * INTO v_context FROM public.whatsapp_manager_context(p_sender_hash) c LIMIT 1;
 IF v_context.shop_id IS NULL OR COALESCE(v_context.operator_role,'') NOT IN ('owner','manager') THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 RETURN public.whatsapp_return_supplier_claim_goods(v_context.shop_id,p_claim_reference,p_quantity,p_note,p_request_id,v_context.user_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_receive_supplier_claim_replacement_authorized(
 p_sender_hash text,p_claim_reference text,p_location_name text,p_quantity bigint,p_quantity_damaged bigint,p_note text,p_request_id uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_context record;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'Invalid WhatsApp sender context'; END IF;
 SELECT * INTO v_context FROM public.whatsapp_manager_context(p_sender_hash) c LIMIT 1;
 IF v_context.shop_id IS NULL OR COALESCE(v_context.operator_role,'') NOT IN ('owner','manager') THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 RETURN public.whatsapp_receive_supplier_claim_replacement(v_context.shop_id,p_claim_reference,p_location_name,p_quantity,p_quantity_damaged,p_note,p_request_id,v_context.user_id);
END;
$function$;

-- Only the context-validating wrappers remain executable by the webhook's service role.
REVOKE ALL ON FUNCTION public.whatsapp_open_supplier_claim(uuid,text,text,bigint,text,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.whatsapp_respond_supplier_claim(uuid,text,boolean,text,text,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.whatsapp_settle_supplier_claim(uuid,text,text,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.whatsapp_supplier_claim_snapshot(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.whatsapp_return_supplier_claim_goods(uuid,text,bigint,text,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.whatsapp_receive_supplier_claim_replacement(uuid,text,text,bigint,bigint,text,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

REVOKE ALL ON FUNCTION public.whatsapp_open_supplier_claim_authorized(text,text,text,bigint,text,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_respond_supplier_claim_authorized(text,text,boolean,text,text,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_settle_supplier_claim_authorized(text,text,text,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_supplier_claim_snapshot_authorized(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_return_supplier_claim_goods_authorized(text,text,bigint,text,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_receive_supplier_claim_replacement_authorized(text,text,text,bigint,bigint,text,uuid) FROM PUBLIC,anon,authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_open_supplier_claim_authorized(text,text,text,bigint,text,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_respond_supplier_claim_authorized(text,text,boolean,text,text,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_settle_supplier_claim_authorized(text,text,text,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_supplier_claim_snapshot_authorized(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_return_supplier_claim_goods_authorized(text,text,bigint,text,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_receive_supplier_claim_replacement_authorized(text,text,text,bigint,bigint,text,uuid) TO service_role;
