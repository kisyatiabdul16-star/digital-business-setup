CREATE OR REPLACE FUNCTION private.prevent_branch_request_event_mutation()
RETURNS trigger LANGUAGE plpgsql SET search_path=''
AS $function$ BEGIN RAISE EXCEPTION 'Branch procurement audit events are append-only'; END; $function$;
CREATE TRIGGER whatsapp_branch_purchase_request_events_immutable BEFORE UPDATE OR DELETE ON private.whatsapp_branch_purchase_request_events FOR EACH ROW EXECUTE FUNCTION private.prevent_branch_request_event_mutation();
CREATE OR REPLACE FUNCTION public.whatsapp_set_branch_operator_access(p_shop_id uuid,p_target_sender_hash text,p_location_name text,p_grant boolean,p_actor_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE v_role text; v_target_role text; v_location_id uuid;
BEGIN
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators WHERE shop_id=p_shop_id AND sender_hash=p_actor_sender_hash AND status='active' AND revoked_at IS NULL AND operator_role IN ('owner','manager') LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 SELECT operator_role INTO v_target_role FROM private.whatsapp_merchant_operators WHERE shop_id=p_shop_id AND sender_hash=p_target_sender_hash AND status='active' AND revoked_at IS NULL LIMIT 1;
 IF v_target_role IS NULL THEN RAISE EXCEPTION 'Target operator is not active'; END IF;
 IF v_target_role<>'staff' THEN RAISE EXCEPTION 'Location assignments are only for staff operators'; END IF;
 SELECT id INTO v_location_id FROM private.inventory_locations WHERE shop_id=p_shop_id AND is_active=true AND lower(btrim(name))=lower(btrim(p_location_name));
 IF v_location_id IS NULL THEN RAISE EXCEPTION 'Active branch or warehouse not found'; END IF;
 IF p_grant THEN
  INSERT INTO private.whatsapp_operator_location_access(shop_id,sender_hash,location_id,granted_by_sender_hash) VALUES(p_shop_id,p_target_sender_hash,v_location_id,p_actor_sender_hash) ON CONFLICT(shop_id,sender_hash,location_id) DO NOTHING;
 ELSE DELETE FROM private.whatsapp_operator_location_access WHERE shop_id=p_shop_id AND sender_hash=p_target_sender_hash AND location_id=v_location_id; END IF;
 RETURN jsonb_build_object('success',true,'granted',p_grant,'location',p_location_name);
END; $function$;
CREATE OR REPLACE FUNCTION public.whatsapp_create_branch_purchase_request(p_shop_id uuid,p_location_name text,p_currency text,p_reason text,p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE v_role text; v_location_id uuid; v_ref text; v_id uuid;
BEGIN
 IF p_shop_id IS NULL OR p_currency IS NULL OR p_currency !~ '^[A-Z]{3}$' OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 3 AND 500 OR p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'Invalid branch purchase request'; END IF;
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active merchant operator required'; END IF;
 SELECT id INTO v_location_id FROM private.inventory_locations WHERE shop_id=p_shop_id AND is_active=true AND lower(btrim(name))=lower(btrim(p_location_name));
 IF v_location_id IS NULL THEN RAISE EXCEPTION 'Active branch or warehouse not found'; END IF;
 IF v_role='staff' AND NOT EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND location_id=v_location_id) THEN RAISE EXCEPTION 'Staff operator is not assigned to this branch'; END IF;
 v_ref:='BR-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,10));
 INSERT INTO private.whatsapp_branch_purchase_requests(shop_id,location_id,request_reference,currency,reason,requested_by_sender_hash,requester_role) VALUES(p_shop_id,v_location_id,v_ref,p_currency,trim(p_reason),p_sender_hash,v_role) RETURNING id INTO v_id;
 INSERT INTO private.whatsapp_branch_purchase_request_events(shop_id,request_id,request_reference,event_type,actor_role,actor_sender_hash,note) VALUES(p_shop_id,v_id,v_ref,'created',v_role,p_sender_hash,trim(p_reason));
 RETURN jsonb_build_object('success',true,'request_id',v_id,'reference',v_ref,'location',p_location_name,'status','draft');
END; $function$;
CREATE OR REPLACE FUNCTION public.whatsapp_add_branch_purchase_request_item(p_shop_id uuid,p_request_reference text,p_product_name text,p_quantity bigint,p_estimated_unit_cost numeric,p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE v_req private.whatsapp_branch_purchase_requests%ROWTYPE; v_role text; v_product_id uuid; v_product_name text;
BEGIN
 SELECT * INTO v_req FROM private.whatsapp_branch_purchase_requests WHERE shop_id=p_shop_id AND request_reference=upper(btrim(p_request_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Branch purchase request not found'; END IF;
 IF v_req.status<>'draft' THEN RAISE EXCEPTION 'Only draft branch requests can be edited'; END IF;
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active merchant operator required'; END IF;
 IF v_role='staff' AND NOT EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND location_id=v_req.location_id) THEN RAISE EXCEPTION 'Staff operator is not assigned to this branch'; END IF;
 IF v_role='staff' AND v_req.requested_by_sender_hash<>p_sender_hash THEN RAISE EXCEPTION 'Only the request creator can edit this draft'; END IF;
 IF p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 1000000000 OR p_estimated_unit_cost IS NULL OR p_estimated_unit_cost NOT BETWEEN 0 AND 1000000000000 THEN RAISE EXCEPTION 'Invalid requested quantity or estimated cost'; END IF;
 SELECT id,name INTO v_product_id,v_product_name FROM public.products WHERE shop_id=p_shop_id AND is_available=true AND lower(btrim(name))=lower(btrim(p_product_name)) LIMIT 1;
 IF v_product_id IS NULL THEN RAISE EXCEPTION 'Product not found or unavailable'; END IF;
 INSERT INTO private.whatsapp_branch_purchase_request_items(shop_id,request_id,product_id,product_name_snapshot,quantity_requested,estimated_unit_cost) VALUES(p_shop_id,v_req.id,v_product_id,v_product_name,p_quantity,p_estimated_unit_cost);
 INSERT INTO private.whatsapp_branch_purchase_request_events(shop_id,request_id,request_reference,event_type,actor_role,actor_sender_hash,note) VALUES(p_shop_id,v_req.id,v_req.request_reference,'item_added',v_role,p_sender_hash,v_product_name||' x '||p_quantity::text);
 RETURN jsonb_build_object('success',true,'reference',v_req.request_reference,'product',v_product_name,'quantity',p_quantity,'estimated_total',p_quantity*p_estimated_unit_cost,'currency',v_req.currency);
END; $function$;
CREATE OR REPLACE FUNCTION public.whatsapp_submit_branch_purchase_request(p_shop_id uuid,p_request_reference text,p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE v_req private.whatsapp_branch_purchase_requests%ROWTYPE; v_role text; v_count integer; v_total numeric(20,2);
BEGIN
 SELECT * INTO v_req FROM private.whatsapp_branch_purchase_requests WHERE shop_id=p_shop_id AND request_reference=upper(btrim(p_request_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Branch purchase request not found'; END IF;
 IF v_req.status<>'draft' THEN RAISE EXCEPTION 'Only draft requests can be submitted'; END IF;
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active merchant operator required'; END IF;
 IF v_role='staff' AND NOT EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND location_id=v_req.location_id) THEN RAISE EXCEPTION 'Staff operator is not assigned to this branch'; END IF;
 IF v_role='staff' AND v_req.requested_by_sender_hash<>p_sender_hash THEN RAISE EXCEPTION 'Only the request creator can submit this draft'; END IF;
 SELECT count(*),COALESCE(sum(quantity_requested*estimated_unit_cost),0) INTO v_count,v_total FROM private.whatsapp_branch_purchase_request_items WHERE shop_id=p_shop_id AND request_id=v_req.id;
 IF v_count=0 THEN RAISE EXCEPTION 'Branch request requires at least one product'; END IF;
 UPDATE private.whatsapp_branch_purchase_requests SET status='submitted',updated_at=now() WHERE id=v_req.id;
 INSERT INTO private.whatsapp_branch_purchase_request_events(shop_id,request_id,request_reference,event_type,actor_role,actor_sender_hash,note) VALUES(p_shop_id,v_req.id,v_req.request_reference,'submitted',v_role,p_sender_hash,'Submitted for central procurement review');
 RETURN jsonb_build_object('success',true,'reference',v_req.request_reference,'status','submitted','estimated_total',v_total,'currency',v_req.currency);
END; $function$;
REVOKE ALL ON FUNCTION public.whatsapp_set_branch_operator_access(uuid,text,text,boolean,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_set_branch_operator_access(uuid,text,text,boolean,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_create_branch_purchase_request(uuid,text,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_branch_purchase_request(uuid,text,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_add_branch_purchase_request_item(uuid,text,text,bigint,numeric,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_add_branch_purchase_request_item(uuid,text,text,bigint,numeric,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_submit_branch_purchase_request(uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_submit_branch_purchase_request(uuid,text,text) TO service_role;