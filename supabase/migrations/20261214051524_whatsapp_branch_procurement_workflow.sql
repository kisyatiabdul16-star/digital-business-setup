CREATE OR REPLACE FUNCTION public.whatsapp_approve_branch_purchase_request(p_shop_id uuid,p_request_reference text,p_sender_hash text,p_note text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE v_req private.whatsapp_branch_purchase_requests%ROWTYPE; v_role text; v_total numeric(20,2);
BEGIN
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL AND operator_role IN ('owner','manager') LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 SELECT * INTO v_req FROM private.whatsapp_branch_purchase_requests WHERE shop_id=p_shop_id AND request_reference=upper(btrim(p_request_reference)) FOR UPDATE;
 IF NOT FOUND OR v_req.status<>'submitted' THEN RAISE EXCEPTION 'Submitted branch request not found'; END IF;
 IF v_req.requested_by_sender_hash=p_sender_hash THEN RAISE EXCEPTION 'Requester cannot approve own branch request'; END IF;
 IF v_req.requester_role='manager' AND v_role<>'owner' THEN RAISE EXCEPTION 'Manager-originated request requires owner approval'; END IF;
 SELECT COALESCE(sum(quantity_requested*estimated_unit_cost),0) INTO v_total FROM private.whatsapp_branch_purchase_request_items WHERE shop_id=p_shop_id AND request_id=v_req.id;
 UPDATE private.whatsapp_branch_purchase_requests SET status='approved',approved_by_sender_hash=p_sender_hash,approved_at=now(),updated_at=now() WHERE id=v_req.id;
 INSERT INTO private.whatsapp_branch_purchase_request_events(shop_id,request_id,request_reference,event_type,actor_role,actor_sender_hash,note) VALUES(p_shop_id,v_req.id,v_req.request_reference,'approved',v_role,p_sender_hash,NULLIF(btrim(p_note),''));
 RETURN jsonb_build_object('success',true,'reference',v_req.request_reference,'status','approved','estimated_total',v_total,'currency',v_req.currency);
END; $function$;
CREATE OR REPLACE FUNCTION public.whatsapp_reject_branch_purchase_request(p_shop_id uuid,p_request_reference text,p_sender_hash text,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE v_req private.whatsapp_branch_purchase_requests%ROWTYPE; v_role text;
BEGIN
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL AND operator_role IN ('owner','manager') LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 IF p_reason IS NULL OR length(btrim(p_reason))<3 THEN RAISE EXCEPTION 'Rejection reason is required'; END IF;
 SELECT * INTO v_req FROM private.whatsapp_branch_purchase_requests WHERE shop_id=p_shop_id AND request_reference=upper(btrim(p_request_reference)) FOR UPDATE;
 IF NOT FOUND OR v_req.status<>'submitted' THEN RAISE EXCEPTION 'Submitted branch request not found'; END IF;
 IF v_req.requested_by_sender_hash=p_sender_hash THEN RAISE EXCEPTION 'Requester cannot reject own branch request'; END IF;
 IF v_req.requester_role='manager' AND v_role<>'owner' THEN RAISE EXCEPTION 'Manager-originated request requires owner decision'; END IF;
 UPDATE private.whatsapp_branch_purchase_requests SET status='rejected',rejected_by_sender_hash=p_sender_hash,rejected_at=now(),updated_at=now() WHERE id=v_req.id;
 INSERT INTO private.whatsapp_branch_purchase_request_events(shop_id,request_id,request_reference,event_type,actor_role,actor_sender_hash,note) VALUES(p_shop_id,v_req.id,v_req.request_reference,'rejected',v_role,p_sender_hash,trim(p_reason));
 RETURN jsonb_build_object('success',true,'reference',v_req.request_reference,'status','rejected');
END; $function$;
CREATE OR REPLACE FUNCTION public.whatsapp_convert_branch_request_to_po(p_shop_id uuid,p_request_reference text,p_supplier_name text,p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $function$
DECLARE v_req private.whatsapp_branch_purchase_requests%ROWTYPE; v_role text; v_user_id uuid; v_supplier_id uuid; v_supplier_name text; v_po_id uuid; v_po_ref text; v_item_count integer; v_total numeric(20,2); v_result jsonb;
BEGIN
 SELECT operator_role,user_id INTO v_role,v_user_id FROM private.whatsapp_merchant_operators WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL AND operator_role IN ('owner','manager') LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 SELECT * INTO v_req FROM private.whatsapp_branch_purchase_requests WHERE shop_id=p_shop_id AND request_reference=upper(btrim(p_request_reference)) FOR UPDATE;
 IF NOT FOUND OR v_req.status<>'approved' THEN RAISE EXCEPTION 'Approved branch request not found'; END IF;
 IF v_req.requested_by_sender_hash=p_sender_hash THEN RAISE EXCEPTION 'Requester cannot convert own branch request'; END IF;
 SELECT id,supplier_name INTO v_supplier_id,v_supplier_name FROM private.whatsapp_suppliers WHERE shop_id=p_shop_id AND is_active=true AND lower(btrim(supplier_name))=lower(btrim(p_supplier_name)) LIMIT 1;
 IF v_supplier_id IS NULL THEN RAISE EXCEPTION 'Supplier not found or inactive'; END IF;
 v_po_ref:='PO-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,10));
 INSERT INTO private.whatsapp_purchase_orders(shop_id,supplier_id,order_reference,currency,created_by,destination_location_id,source_branch_request_id,notes)
 VALUES(p_shop_id,v_supplier_id,v_po_ref,v_req.currency,v_user_id,v_req.location_id,v_req.id,'Generated from branch request '||v_req.request_reference) RETURNING id INTO v_po_id;
 INSERT INTO private.whatsapp_purchase_order_items(shop_id,purchase_order_id,product_id,product_name_snapshot,quantity_ordered,unit_cost)
 SELECT p_shop_id,v_po_id,product_id,product_name_snapshot,quantity_requested,estimated_unit_cost FROM private.whatsapp_branch_purchase_request_items WHERE shop_id=p_shop_id AND request_id=v_req.id;
 SELECT count(*),COALESCE(sum(quantity_ordered*unit_cost),0) INTO v_item_count,v_total FROM private.whatsapp_purchase_order_items WHERE shop_id=p_shop_id AND purchase_order_id=v_po_id;
 v_result:=public.whatsapp_request_purchase_approval(p_shop_id,v_po_ref,p_sender_hash,'Branch requisition '||v_req.request_reference||' approved; '||v_item_count::text||' product lines');
 UPDATE private.whatsapp_branch_purchase_requests SET status='converted',converted_purchase_order_id=v_po_id,updated_at=now() WHERE id=v_req.id;
 INSERT INTO private.whatsapp_branch_purchase_request_events(shop_id,request_id,request_reference,event_type,actor_role,actor_sender_hash,note) VALUES(p_shop_id,v_req.id,v_req.request_reference,'converted',v_role,p_sender_hash,'Purchase order '||v_po_ref||' created and approval requested');
 RETURN jsonb_build_object('success',true,'request_reference',v_req.request_reference,'purchase_order_reference',v_po_ref,'supplier',v_supplier_name,'destination_location_id',v_req.location_id,'line_count',v_item_count,'estimated_total',v_total,'currency',v_req.currency,'approval_status',v_result->>'status');
END; $function$;
CREATE OR REPLACE FUNCTION public.whatsapp_branch_purchase_request_snapshot(p_shop_id uuid,p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE v_role text;
BEGIN
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active merchant operator required'; END IF;
 RETURN jsonb_build_object(
 'pending_count',(SELECT count(*) FROM private.whatsapp_branch_purchase_requests r WHERE r.shop_id=p_shop_id AND r.status='submitted' AND (v_role IN ('owner','manager') OR EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access a WHERE a.shop_id=r.shop_id AND a.location_id=r.location_id AND a.sender_hash=p_sender_hash))),
 'requests',COALESCE((SELECT jsonb_agg(jsonb_build_object('reference',r.request_reference,'location',l.name,'status',r.status,'currency',r.currency,'reason',r.reason,'requester_role',r.requester_role,'created_at',r.created_at,'estimated_total',tot.amount,'items',tot.items) ORDER BY r.created_at DESC)
 FROM private.whatsapp_branch_purchase_requests r JOIN private.inventory_locations l ON l.shop_id=r.shop_id AND l.id=r.location_id
 CROSS JOIN LATERAL (SELECT COALESCE(sum(i.quantity_requested*i.estimated_unit_cost),0) amount,COALESCE(jsonb_agg(jsonb_build_object('product',i.product_name_snapshot,'quantity',i.quantity_requested,'estimated_unit_cost',i.estimated_unit_cost) ORDER BY i.product_name_snapshot),'[]'::jsonb) items FROM private.whatsapp_branch_purchase_request_items i WHERE i.shop_id=r.shop_id AND i.request_id=r.id)
 WHERE r.shop_id=p_shop_id AND r.status IN ('submitted','approved') AND (v_role IN ('owner','manager') OR EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access a WHERE a.shop_id=r.shop_id AND a.location_id=r.location_id AND a.sender_hash=p_sender_hash))),'[]'::jsonb),
 'aggregated_demand',COALESCE((SELECT jsonb_agg(jsonb_build_object('product',d.product_name,'currency',d.currency,'requested_units',d.requested_units,'estimated_value',d.estimated_value,'locations',d.locations) ORDER BY d.product_name,d.currency)
 FROM (SELECT i.product_name_snapshot product_name,r.currency,sum(i.quantity_requested) requested_units,sum(i.quantity_requested*i.estimated_unit_cost) estimated_value,
 jsonb_agg(jsonb_build_object('location',l.name,'quantity',i.quantity_requested,'available_stock',COALESCE(b.available,b.on_hand-b.reserved-b.blocked,0),'net_gap',greatest(i.quantity_requested-COALESCE(b.available,b.on_hand-b.reserved-b.blocked,0),0)) ORDER BY l.name) locations
 FROM private.whatsapp_branch_purchase_requests r JOIN private.whatsapp_branch_purchase_request_items i ON i.shop_id=r.shop_id AND i.request_id=r.id
 JOIN private.inventory_locations l ON l.shop_id=r.shop_id AND l.id=r.location_id LEFT JOIN private.inventory_balances b ON b.shop_id=r.shop_id AND b.location_id=r.location_id AND b.product_id=i.product_id
 WHERE r.shop_id=p_shop_id AND r.status IN ('submitted','approved') AND (v_role IN ('owner','manager') OR EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access a WHERE a.shop_id=r.shop_id AND a.location_id=r.location_id AND a.sender_hash=p_sender_hash))
 GROUP BY i.product_name_snapshot,r.currency) d),'[]'::jsonb),
 'assignments',CASE WHEN v_role IN ('owner','manager') THEN COALESCE((SELECT jsonb_agg(jsonb_build_object('staff_name',COALESCE(o.display_name,'Staff'),'location',l.name) ORDER BY o.display_name,l.name) FROM private.whatsapp_operator_location_access a JOIN private.whatsapp_merchant_operators o ON o.shop_id=a.shop_id AND o.sender_hash=a.sender_hash JOIN private.inventory_locations l ON l.shop_id=a.shop_id AND l.id=a.location_id WHERE a.shop_id=p_shop_id AND o.status='active' AND o.revoked_at IS NULL),'[]'::jsonb) ELSE '[]'::jsonb END);
END; $function$;
CREATE OR REPLACE FUNCTION private.enforce_purchase_order_destination()
RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $function$
DECLARE v_destination uuid;
BEGIN
 SELECT destination_location_id INTO v_destination FROM private.whatsapp_purchase_orders WHERE shop_id=NEW.shop_id AND id=NEW.purchase_order_id;
 IF v_destination IS NOT NULL AND NEW.location_id<>v_destination THEN RAISE EXCEPTION 'Goods must be received at the branch destination assigned to this purchase order'; END IF;
 RETURN NEW;
END; $function$;
CREATE TRIGGER whatsapp_purchase_receipt_destination_guard BEFORE INSERT ON private.whatsapp_purchase_receipts FOR EACH ROW EXECUTE FUNCTION private.enforce_purchase_order_destination();
REVOKE ALL ON FUNCTION public.whatsapp_approve_branch_purchase_request(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_approve_branch_purchase_request(uuid,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_reject_branch_purchase_request(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_reject_branch_purchase_request(uuid,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_convert_branch_request_to_po(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_convert_branch_request_to_po(uuid,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_branch_purchase_request_snapshot(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_branch_purchase_request_snapshot(uuid,text) TO service_role;