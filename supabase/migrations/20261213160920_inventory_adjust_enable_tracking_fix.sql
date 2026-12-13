-- Ensure stock adjustments also enable tracking when a product setting already exists.
CREATE OR REPLACE FUNCTION public.whatsapp_inventory_adjust_stock(
 p_sender_hash text,p_product_name text,p_delta bigint,p_request_id uuid,p_note text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_shop uuid; v_user uuid; v_role text; v_pid uuid; v_name text; v_matches integer;
 v_location uuid; v_on_hand bigint; v_reserved bigint; v_new bigint;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' OR p_product_name IS NULL
 OR char_length(btrim(p_product_name)) NOT BETWEEN 1 AND 150 OR p_delta IS NULL OR p_delta=0
 OR abs(p_delta)>1000000000 OR p_request_id IS NULL OR (p_note IS NOT NULL AND char_length(p_note)>500)
 THEN RAISE EXCEPTION 'Invalid stock adjustment'; END IF;
 SELECT shop_id,user_id,operator_role INTO v_shop,v_user,v_role FROM public.whatsapp_manager_context(p_sender_hash);
 IF NOT FOUND OR v_role NOT IN('owner','manager') THEN RAISE EXCEPTION 'Permission denied'; END IF;
 IF EXISTS(SELECT 1 FROM private.inventory_movements WHERE request_id=p_request_id)
 THEN RETURN jsonb_build_object('success',true,'duplicate',true); END IF;
 SELECT count(*)::int INTO v_matches FROM public.products WHERE shop_id=v_shop AND lower(btrim(name))=lower(btrim(p_product_name));
 IF v_matches=0 THEN RAISE EXCEPTION 'Product not found'; END IF;
 IF v_matches>1 THEN RAISE EXCEPTION 'Product name is ambiguous'; END IF;
 SELECT id,name INTO v_pid,v_name FROM public.products WHERE shop_id=v_shop AND lower(btrim(name))=lower(btrim(p_product_name)) FOR UPDATE;
 SELECT id INTO v_location FROM private.inventory_locations WHERE shop_id=v_shop AND is_active ORDER BY priority,created_at LIMIT 1;
 IF v_location IS NULL THEN RAISE EXCEPTION 'No active inventory location'; END IF;
 INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled) VALUES(v_shop,v_pid,true)
 ON CONFLICT(shop_id,product_id) DO UPDATE SET tracking_enabled=true,updated_at=now();
 INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand) VALUES(v_shop,v_location,v_pid,0)
 ON CONFLICT(location_id,product_id) DO NOTHING;
 SELECT on_hand,reserved INTO v_on_hand,v_reserved FROM private.inventory_balances
 WHERE location_id=v_location AND product_id=v_pid FOR UPDATE;
 v_new:=v_on_hand+p_delta;
 IF v_new<v_reserved OR v_new<0 THEN RAISE EXCEPTION 'Adjustment would reduce stock below reserved quantity'; END IF;
 UPDATE private.inventory_balances SET on_hand=v_new,updated_at=now() WHERE location_id=v_location AND product_id=v_pid;
 INSERT INTO private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,request_id,actor_user_id,note)
 VALUES(v_shop,v_location,v_pid,CASE WHEN p_delta>0 THEN 'adjustment_in' ELSE 'adjustment_out' END,abs(p_delta),p_delta,p_request_id,v_user,p_note);
 RETURN jsonb_build_object('success',true,'product_id',v_pid,'product_name',v_name,'on_hand',v_new,'reserved',v_reserved,'available',v_new-v_reserved);
END; $f$;
REVOKE ALL ON FUNCTION public.whatsapp_inventory_adjust_stock(text,text,bigint,uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_adjust_stock(text,text,bigint,uuid,text) TO service_role;