CREATE TABLE IF NOT EXISTS private.whatsapp_purchase_receipts (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), shop_id uuid NOT NULL, purchase_order_id uuid NOT NULL,
 purchase_order_item_id uuid NOT NULL REFERENCES private.whatsapp_purchase_order_items(id),
 location_id uuid NOT NULL REFERENCES private.inventory_locations(id),
 quantity_received bigint NOT NULL CHECK(quantity_received>0), request_id uuid NOT NULL,
 actor_user_id uuid, received_at timestamptz NOT NULL DEFAULT now(),
 FOREIGN KEY(shop_id,purchase_order_id) REFERENCES private.whatsapp_purchase_orders(shop_id,id),
 UNIQUE(shop_id,request_id)
);
CREATE INDEX IF NOT EXISTS whatsapp_purchase_receipts_order_idx ON private.whatsapp_purchase_receipts(shop_id,purchase_order_id,received_at DESC);
ALTER TABLE private.whatsapp_purchase_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.whatsapp_purchase_receipts FROM PUBLIC,anon,authenticated;
GRANT ALL ON private.whatsapp_purchase_receipts TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_submit_purchase_order(p_shop_id uuid,p_order_reference text,p_actor_user_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE v_po private.whatsapp_purchase_orders%ROWTYPE;
BEGIN
 SELECT * INTO v_po FROM private.whatsapp_purchase_orders WHERE shop_id=p_shop_id AND order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
 IF v_po.status<>'draft' THEN RAISE EXCEPTION 'Only draft purchase orders can be submitted'; END IF;
 UPDATE private.whatsapp_purchase_orders SET status='submitted',submitted_at=now(),updated_at=now() WHERE id=v_po.id;
 RETURN jsonb_build_object('success',true,'reference',v_po.order_reference,'status','submitted');
END; $$;

CREATE OR REPLACE FUNCTION public.whatsapp_receive_purchase_order(
 p_shop_id uuid,p_order_reference text,p_product_name text,p_quantity bigint,p_location_name text,p_request_id uuid,p_actor_user_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE v_po private.whatsapp_purchase_orders%ROWTYPE; v_item private.whatsapp_purchase_order_items%ROWTYPE;
 v_location_id uuid; v_remaining bigint; v_new_received bigint; v_total bigint; v_ordered_total bigint;
 v_receipt_id uuid; v_on_hand bigint; v_new_status text;
BEGIN
 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 1000000000
  OR p_order_reference IS NULL OR length(btrim(p_order_reference)) NOT BETWEEN 3 AND 40
  OR p_product_name IS NULL OR length(btrim(p_product_name)) NOT BETWEEN 1 AND 200
  OR p_location_name IS NULL OR length(btrim(p_location_name)) NOT BETWEEN 1 AND 120 THEN RAISE EXCEPTION 'Invalid goods receipt request'; END IF;
 IF EXISTS(SELECT 1 FROM private.whatsapp_purchase_receipts WHERE shop_id=p_shop_id AND request_id=p_request_id) THEN
  SELECT id INTO v_receipt_id FROM private.whatsapp_purchase_receipts WHERE shop_id=p_shop_id AND request_id=p_request_id;
  RETURN jsonb_build_object('success',true,'duplicate',true,'receipt_id',v_receipt_id);
 END IF;
 SELECT * INTO v_po FROM private.whatsapp_purchase_orders WHERE shop_id=p_shop_id AND order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
 IF v_po.status NOT IN ('submitted','partially_received') THEN RAISE EXCEPTION 'Purchase order must be submitted before receiving goods'; END IF;
 SELECT * INTO v_item FROM private.whatsapp_purchase_order_items WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id
  AND lower(btrim(product_name_snapshot))=lower(btrim(p_product_name)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Product not found in purchase order'; END IF;
 v_remaining:=v_item.quantity_ordered-v_item.quantity_received;
 IF p_quantity>v_remaining THEN RAISE EXCEPTION 'Received quantity exceeds outstanding quantity'; END IF;
 SELECT id INTO v_location_id FROM private.inventory_locations WHERE shop_id=p_shop_id AND is_active=true
  AND lower(btrim(name))=lower(btrim(p_location_name)) FOR UPDATE;
 IF v_location_id IS NULL THEN RAISE EXCEPTION 'Active inventory location not found'; END IF;
 INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled) VALUES(p_shop_id,v_item.product_id,true)
 ON CONFLICT(shop_id,product_id) DO UPDATE SET tracking_enabled=true,updated_at=now();
 INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand) VALUES(p_shop_id,v_location_id,v_item.product_id,0)
 ON CONFLICT(location_id,product_id) DO NOTHING;
 UPDATE private.inventory_balances SET on_hand=on_hand+p_quantity,updated_at=now()
 WHERE shop_id=p_shop_id AND location_id=v_location_id AND product_id=v_item.product_id RETURNING on_hand INTO v_on_hand;
 IF NOT FOUND THEN RAISE EXCEPTION 'Inventory balance could not be created'; END IF;
 INSERT INTO private.whatsapp_purchase_receipts(shop_id,purchase_order_id,purchase_order_item_id,location_id,quantity_received,request_id,actor_user_id)
 VALUES(p_shop_id,v_po.id,v_item.id,v_location_id,p_quantity,p_request_id,p_actor_user_id) RETURNING id INTO v_receipt_id;
 INSERT INTO private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,reference_type,reference_id,request_id,actor_user_id,note)
 VALUES(p_shop_id,v_location_id,v_item.product_id,'receive',p_quantity,p_quantity,'purchase_order',v_po.id,p_request_id,p_actor_user_id,
 'Goods received against purchase order '||v_po.order_reference||'; receipt '||v_receipt_id::text);
 v_new_received:=v_item.quantity_received+p_quantity;
 UPDATE private.whatsapp_purchase_order_items SET quantity_received=v_new_received WHERE id=v_item.id;
 SELECT COALESCE(sum(quantity_received),0),COALESCE(sum(quantity_ordered),0) INTO v_total,v_ordered_total
 FROM private.whatsapp_purchase_order_items WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id;
 v_new_status:=CASE WHEN v_total=v_ordered_total THEN 'received' ELSE 'partially_received' END;
 UPDATE private.whatsapp_purchase_orders SET status=v_new_status,received_at=CASE WHEN v_new_status='received' THEN now() ELSE received_at END,updated_at=now() WHERE id=v_po.id;
 RETURN jsonb_build_object('success',true,'duplicate',false,'receipt_id',v_receipt_id,'reference',v_po.order_reference,
 'product',v_item.product_name_snapshot,'quantity_received_now',p_quantity,'quantity_received_total',v_new_received,
 'quantity_ordered',v_item.quantity_ordered,'remaining',v_item.quantity_ordered-v_new_received,'location',p_location_name,
 'on_hand',v_on_hand,'status',v_new_status);
END; $$;

CREATE OR REPLACE FUNCTION public.whatsapp_purchase_order_snapshot(p_shop_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT jsonb_build_object(
 'supplier_count',(SELECT count(*) FROM private.whatsapp_suppliers WHERE shop_id=p_shop_id AND is_active),
 'suppliers',COALESCE((SELECT jsonb_agg(jsonb_build_object('name',supplier_name,'phone',contact_phone) ORDER BY supplier_name) FROM private.whatsapp_suppliers WHERE shop_id=p_shop_id AND is_active),'[]'::jsonb),
 'locations',COALESCE((SELECT jsonb_agg(name ORDER BY priority,created_at) FROM private.inventory_locations WHERE shop_id=p_shop_id AND is_active),'[]'::jsonb),
 'open_purchase_orders',(SELECT count(*) FROM private.whatsapp_purchase_orders WHERE shop_id=p_shop_id AND status IN ('draft','submitted','partially_received')),
 'orders',COALESCE((SELECT jsonb_agg(jsonb_build_object('reference',po.order_reference,'supplier',s.supplier_name,'status',po.status,'product',i.product_name_snapshot,
 'quantity_ordered',i.quantity_ordered,'quantity_received',i.quantity_received,'unit_cost',i.unit_cost,'currency',po.currency,'created_at',po.created_at)
 ORDER BY po.created_at DESC) FROM private.whatsapp_purchase_orders po JOIN private.whatsapp_suppliers s ON s.id=po.supplier_id AND s.shop_id=po.shop_id
 JOIN private.whatsapp_purchase_order_items i ON i.purchase_order_id=po.id AND i.shop_id=po.shop_id WHERE po.shop_id=p_shop_id AND po.status<>'cancelled'),'[]'::jsonb)
 ); $$;
REVOKE ALL ON FUNCTION public.whatsapp_submit_purchase_order(uuid,text,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_receive_purchase_order(uuid,text,text,bigint,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_submit_purchase_order(uuid,text,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_receive_purchase_order(uuid,text,text,bigint,text,uuid,uuid) TO service_role;