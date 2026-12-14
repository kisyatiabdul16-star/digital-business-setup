CREATE OR REPLACE FUNCTION public.whatsapp_convert_branch_request_to_po(p_shop_id uuid,p_request_reference text,p_supplier_name text,p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_req private.whatsapp_branch_purchase_requests%ROWTYPE; v_role text; v_user_id uuid;
 v_supplier_id uuid; v_supplier_name text; v_po_id uuid; v_po_ref text;
 v_item_count integer; v_total numeric(20,2); v_result jsonb; v_po_status text; v_approval_status text;
BEGIN
 SELECT operator_role,user_id INTO v_role,v_user_id FROM private.whatsapp_merchant_operators
 WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL
 AND operator_role IN ('owner','manager') LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 SELECT * INTO v_req FROM private.whatsapp_branch_purchase_requests
 WHERE shop_id=p_shop_id AND request_reference=upper(btrim(p_request_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Branch request not found'; END IF;
 IF v_req.status='converted' AND v_req.converted_purchase_order_id IS NOT NULL THEN
  SELECT po.order_reference,s.supplier_name,po.status,po.approval_status,po.id
   INTO v_po_ref,v_supplier_name,v_po_status,v_approval_status,v_po_id
  FROM private.whatsapp_purchase_orders po JOIN private.whatsapp_suppliers s
   ON s.shop_id=po.shop_id AND s.id=po.supplier_id
  WHERE po.shop_id=p_shop_id AND po.id=v_req.converted_purchase_order_id;
  SELECT count(*),COALESCE(sum(quantity_ordered*unit_cost),0) INTO v_item_count,v_total
  FROM private.whatsapp_purchase_order_items WHERE shop_id=p_shop_id AND purchase_order_id=v_po_id;
  RETURN jsonb_build_object('success',true,'duplicate',true,'request_reference',v_req.request_reference,
   'purchase_order_reference',v_po_ref,'supplier',v_supplier_name,'destination_location_id',v_req.location_id,
   'line_count',v_item_count,'estimated_total',v_total,'currency',v_req.currency,
   'approval_status',v_approval_status,'purchase_order_status',v_po_status);
 END IF;
 IF v_req.status<>'approved' THEN RAISE EXCEPTION 'Approved branch request not found'; END IF;
 IF v_req.requested_by_sender_hash=p_sender_hash THEN RAISE EXCEPTION 'Requester cannot convert own branch request'; END IF;
 SELECT id,supplier_name INTO v_supplier_id,v_supplier_name FROM private.whatsapp_suppliers
 WHERE shop_id=p_shop_id AND is_active=true AND lower(btrim(supplier_name))=lower(btrim(p_supplier_name)) LIMIT 1;
 IF v_supplier_id IS NULL THEN RAISE EXCEPTION 'Supplier not found or inactive'; END IF;
 v_po_ref:='PO-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,10));
 INSERT INTO private.whatsapp_purchase_orders(shop_id,supplier_id,order_reference,currency,created_by,destination_location_id,source_branch_request_id,notes)
 VALUES(p_shop_id,v_supplier_id,v_po_ref,v_req.currency,v_user_id,v_req.location_id,v_req.id,'Generated from branch request '||v_req.request_reference)
 RETURNING id INTO v_po_id;
 INSERT INTO private.whatsapp_purchase_order_items(shop_id,purchase_order_id,product_id,product_name_snapshot,quantity_ordered,unit_cost)
 SELECT p_shop_id,v_po_id,product_id,product_name_snapshot,quantity_requested,estimated_unit_cost
 FROM private.whatsapp_branch_purchase_request_items WHERE shop_id=p_shop_id AND request_id=v_req.id;
 SELECT count(*),COALESCE(sum(quantity_ordered*unit_cost),0) INTO v_item_count,v_total
 FROM private.whatsapp_purchase_order_items WHERE shop_id=p_shop_id AND purchase_order_id=v_po_id;
 v_result:=public.whatsapp_request_purchase_approval(p_shop_id,v_po_ref,p_sender_hash,
  'Branch requisition '||v_req.request_reference||' approved; '||v_item_count::text||' product lines');
 UPDATE private.whatsapp_branch_purchase_requests SET status='converted',converted_purchase_order_id=v_po_id,updated_at=now() WHERE id=v_req.id;
 INSERT INTO private.whatsapp_branch_purchase_request_events(shop_id,request_id,request_reference,event_type,actor_role,actor_sender_hash,note)
 VALUES(p_shop_id,v_req.id,v_req.request_reference,'converted',v_role,p_sender_hash,'Purchase order '||v_po_ref||' created and approval requested');
 RETURN jsonb_build_object('success',true,'duplicate',false,'request_reference',v_req.request_reference,
  'purchase_order_reference',v_po_ref,'supplier',v_supplier_name,'destination_location_id',v_req.location_id,
  'line_count',v_item_count,'estimated_total',v_total,'currency',v_req.currency,'approval_status',v_result->>'status');
END;
$function$;
REVOKE ALL ON FUNCTION public.whatsapp_convert_branch_request_to_po(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_convert_branch_request_to_po(uuid,text,text,text) TO service_role;