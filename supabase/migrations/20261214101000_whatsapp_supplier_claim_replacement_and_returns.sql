CREATE TABLE IF NOT EXISTS private.whatsapp_supplier_claim_returns (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 claim_id uuid NOT NULL REFERENCES private.whatsapp_supplier_claims(id) ON DELETE RESTRICT,
 source_receipt_id uuid NOT NULL REFERENCES private.whatsapp_purchase_receipts(id),
 quantity_returned bigint NOT NULL CHECK(quantity_returned>0),
 return_note text NOT NULL CHECK(length(btrim(return_note)) BETWEEN 3 AND 500),
 request_id uuid NOT NULL,
 actor_user_id uuid,
 created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(shop_id,request_id)
);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_claim_returns_claim_fk_idx ON private.whatsapp_supplier_claim_returns(claim_id);
CREATE TABLE IF NOT EXISTS private.whatsapp_supplier_claim_replacements (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 claim_id uuid NOT NULL REFERENCES private.whatsapp_supplier_claims(id) ON DELETE RESTRICT,
 location_id uuid NOT NULL REFERENCES private.inventory_locations(id),
 quantity_received bigint NOT NULL CHECK(quantity_received>0),
 quantity_damaged bigint NOT NULL DEFAULT 0 CHECK(quantity_damaged>=0 AND quantity_damaged<=quantity_received),
 replacement_note text NOT NULL CHECK(length(btrim(replacement_note)) BETWEEN 3 AND 500),
 request_id uuid NOT NULL,
 actor_user_id uuid,
 created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(shop_id,request_id)
);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_claim_replacements_claim_fk_idx ON private.whatsapp_supplier_claim_replacements(claim_id);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_claim_replacements_location_fk_idx ON private.whatsapp_supplier_claim_replacements(location_id);
ALTER TABLE private.whatsapp_supplier_claim_returns ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_supplier_claim_replacements ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.whatsapp_supplier_claim_returns,private.whatsapp_supplier_claim_replacements FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT ON private.whatsapp_supplier_claim_returns TO service_role;
GRANT SELECT,INSERT ON private.whatsapp_supplier_claim_replacements TO service_role;
ALTER TABLE private.whatsapp_supplier_claim_events DROP CONSTRAINT IF EXISTS whatsapp_supplier_claim_events_event_type_check;
ALTER TABLE private.whatsapp_supplier_claim_events ADD CONSTRAINT whatsapp_supplier_claim_events_event_type_check
 CHECK(event_type IN ('opened','supplier_accepted','supplier_rejected','settled','goods_returned','replacement_received'));
CREATE OR REPLACE FUNCTION public.whatsapp_return_supplier_claim_goods(p_shop_id uuid, p_claim_reference text, p_quantity bigint, p_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_claim private.whatsapp_supplier_claims%ROWTYPE; v_receipt private.whatsapp_purchase_receipts%ROWTYPE;
 v_returned bigint; v_product_id uuid; v_balance private.inventory_balances%ROWTYPE;
BEGIN
 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 1000000000
 OR p_note IS NULL OR length(btrim(p_note)) NOT BETWEEN 3 AND 500 THEN RAISE EXCEPTION 'Invalid supplier return request'; END IF;
 SELECT * INTO v_claim FROM private.whatsapp_supplier_claims
 WHERE shop_id=p_shop_id AND claim_reference=upper(btrim(p_claim_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Supplier claim not found'; END IF;
 IF EXISTS(SELECT 1 FROM private.whatsapp_supplier_claim_returns WHERE shop_id=p_shop_id AND request_id=p_request_id) THEN
  RETURN jsonb_build_object('success',true,'duplicate',true,'reference',v_claim.claim_reference);
 END IF;
 IF v_claim.status<>'supplier_accepted' THEN RAISE EXCEPTION 'Supplier must accept claim before goods are returned'; END IF;
 SELECT * INTO v_receipt FROM private.whatsapp_purchase_receipts WHERE id=v_claim.source_receipt_id AND shop_id=p_shop_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Source receipt not found'; END IF;
 SELECT COALESCE(sum(quantity_returned),0) INTO v_returned FROM private.whatsapp_supplier_claim_returns
 WHERE shop_id=p_shop_id AND claim_id=v_claim.id;
 IF p_quantity>v_claim.quantity_claimed-v_returned THEN RAISE EXCEPTION 'Return quantity exceeds unreturned claimed quantity'; END IF;
 SELECT product_id INTO v_product_id FROM private.whatsapp_purchase_order_items WHERE id=v_claim.purchase_order_item_id AND shop_id=p_shop_id;
 SELECT * INTO v_balance FROM private.inventory_balances WHERE shop_id=p_shop_id
 AND location_id=v_receipt.location_id AND product_id=v_product_id FOR UPDATE;
 IF NOT FOUND OR v_balance.blocked<p_quantity OR v_balance.on_hand<p_quantity THEN
  RAISE EXCEPTION 'Blocked inventory is insufficient at the source location';
 END IF;
 UPDATE private.inventory_balances SET on_hand=on_hand-p_quantity,blocked=blocked-p_quantity,updated_at=now()
 WHERE id=v_balance.id;
 INSERT INTO private.whatsapp_supplier_claim_returns(shop_id,claim_id,source_receipt_id,quantity_returned,return_note,request_id,actor_user_id)
 VALUES(p_shop_id,v_claim.id,v_receipt.id,p_quantity,btrim(p_note),p_request_id,p_actor_user_id);
 INSERT INTO private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,delta_blocked,
 reference_type,reference_id,request_id,actor_user_id,note)
 VALUES(p_shop_id,v_receipt.location_id,v_product_id,'adjustment_out',p_quantity,-p_quantity,-p_quantity,
 'supplier_claim',v_claim.id,p_request_id,p_actor_user_id,'Damaged goods returned to supplier; claim '||v_claim.claim_reference||'; '||btrim(p_note));
 INSERT INTO private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,from_status,to_status,note,actor_user_id,request_id)
 VALUES(p_shop_id,v_claim.id,'goods_returned',v_claim.status,v_claim.status,btrim(p_note),p_actor_user_id,p_request_id);
 RETURN jsonb_build_object('success',true,'reference',v_claim.claim_reference,'quantity_returned_now',p_quantity,
 'quantity_returned_total',v_returned+p_quantity,'quantity_claimed',v_claim.quantity_claimed,
 'on_hand_after',v_balance.on_hand-p_quantity,'blocked_after',v_balance.blocked-p_quantity);
END;
$function$

CREATE OR REPLACE FUNCTION public.whatsapp_receive_supplier_claim_replacement(p_shop_id uuid, p_claim_reference text, p_location_name text, p_quantity bigint, p_quantity_damaged bigint, p_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_claim private.whatsapp_supplier_claims%ROWTYPE; v_location_id uuid; v_product_id uuid;
 v_good bigint; v_old_good bigint; v_balance private.inventory_balances%ROWTYPE; v_status text;
BEGIN
 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 1000000000
 OR p_quantity_damaged IS NULL OR p_quantity_damaged<0 OR p_quantity_damaged>p_quantity
 OR p_location_name IS NULL OR length(btrim(p_location_name)) NOT BETWEEN 1 AND 120
 OR p_note IS NULL OR length(btrim(p_note)) NOT BETWEEN 3 AND 500 THEN RAISE EXCEPTION 'Invalid replacement receipt'; END IF;
 SELECT * INTO v_claim FROM private.whatsapp_supplier_claims
 WHERE shop_id=p_shop_id AND claim_reference=upper(btrim(p_claim_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Supplier claim not found'; END IF;
 IF EXISTS(SELECT 1 FROM private.whatsapp_supplier_claim_replacements WHERE shop_id=p_shop_id AND request_id=p_request_id) THEN
  RETURN jsonb_build_object('success',true,'duplicate',true,'reference',v_claim.claim_reference,'status',v_claim.status);
 END IF;
 IF v_claim.status<>'supplier_accepted' OR v_claim.expected_resolution<>'replacement' THEN
  RAISE EXCEPTION 'Only accepted replacement claims can receive replacement goods';
 END IF;
 SELECT id INTO v_location_id FROM private.inventory_locations
 WHERE shop_id=p_shop_id AND is_active=true AND lower(btrim(name))=lower(btrim(p_location_name)) FOR UPDATE;
 IF v_location_id IS NULL THEN RAISE EXCEPTION 'Active inventory location not found'; END IF;
 SELECT product_id INTO v_product_id FROM private.whatsapp_purchase_order_items WHERE id=v_claim.purchase_order_item_id AND shop_id=p_shop_id;
 v_good:=p_quantity-p_quantity_damaged;
 SELECT COALESCE(sum(quantity_received-quantity_damaged),0) INTO v_old_good
 FROM private.whatsapp_supplier_claim_replacements WHERE shop_id=p_shop_id AND claim_id=v_claim.id;
 IF v_good+v_old_good>v_claim.quantity_claimed THEN RAISE EXCEPTION 'Good replacement quantity exceeds outstanding claim quantity'; END IF;
 INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled)
 VALUES(p_shop_id,v_product_id,true) ON CONFLICT(shop_id,product_id) DO UPDATE SET tracking_enabled=true,updated_at=now();
 INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand,blocked)
 VALUES(p_shop_id,v_location_id,v_product_id,0,0) ON CONFLICT(location_id,product_id) DO NOTHING;
 UPDATE private.inventory_balances SET on_hand=on_hand+p_quantity,blocked=blocked+p_quantity_damaged,updated_at=now()
 WHERE shop_id=p_shop_id AND location_id=v_location_id AND product_id=v_product_id RETURNING * INTO v_balance;
 INSERT INTO private.whatsapp_supplier_claim_replacements(shop_id,claim_id,location_id,quantity_received,quantity_damaged,replacement_note,request_id,actor_user_id)
 VALUES(p_shop_id,v_claim.id,v_location_id,p_quantity,p_quantity_damaged,btrim(p_note),p_request_id,p_actor_user_id);
 INSERT INTO private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,delta_blocked,
 reference_type,reference_id,request_id,actor_user_id,note)
 VALUES(p_shop_id,v_location_id,v_product_id,'receive',p_quantity,p_quantity,p_quantity_damaged,
 'supplier_claim',v_claim.id,p_request_id,p_actor_user_id,'Supplier replacement received for claim '||v_claim.claim_reference||'; good='||v_good||'; damaged='||p_quantity_damaged||'; '||btrim(p_note));
 INSERT INTO private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,from_status,to_status,note,actor_user_id,request_id)
 VALUES(p_shop_id,v_claim.id,'replacement_received',v_claim.status,v_claim.status,btrim(p_note),p_actor_user_id,p_request_id);
 v_status:=v_claim.status;
 IF v_old_good+v_good=v_claim.quantity_claimed THEN
  UPDATE private.whatsapp_supplier_claims SET status='settled',settlement_note='Replacement goods received and inspected: '||btrim(p_note),
   settled_at=now(),updated_at=now() WHERE id=v_claim.id;
  INSERT INTO private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,from_status,to_status,resolution_method,note,actor_user_id,request_id)
  VALUES(p_shop_id,v_claim.id,'settled','supplier_accepted','settled','replacement','Replacement quantity fulfilled',p_actor_user_id,gen_random_uuid());
  v_status:='settled';
 END IF;
 RETURN jsonb_build_object('success',true,'reference',v_claim.claim_reference,'quantity_received_now',p_quantity,
  'quantity_good_now',v_good,'quantity_damaged_now',p_quantity_damaged,'good_replacements_total',v_old_good+v_good,
  'quantity_claimed',v_claim.quantity_claimed,'status',v_status,'location',p_location_name,
  'on_hand',v_balance.on_hand,'blocked',v_balance.blocked,'available',v_balance.available);
END;
$function$

CREATE OR REPLACE FUNCTION public.whatsapp_settle_supplier_claim(p_shop_id uuid, p_claim_reference text, p_settlement_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_claim private.whatsapp_supplier_claims%ROWTYPE;
BEGIN
 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_claim_reference IS NULL
 OR p_settlement_note IS NULL OR length(btrim(p_settlement_note)) NOT BETWEEN 3 AND 500 THEN
  RAISE EXCEPTION 'Invalid supplier claim settlement';
 END IF;
 SELECT * INTO v_claim FROM private.whatsapp_supplier_claims
 WHERE shop_id=p_shop_id AND claim_reference=upper(btrim(p_claim_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Supplier claim not found'; END IF;
 IF EXISTS(SELECT 1 FROM private.whatsapp_supplier_claim_events WHERE shop_id=p_shop_id AND request_id=p_request_id) THEN
  RETURN jsonb_build_object('success',true,'duplicate',true,'reference',v_claim.claim_reference,'status',v_claim.status);
 END IF;
 IF v_claim.status<>'supplier_accepted' THEN RAISE EXCEPTION 'Only supplier-accepted claims can be settled'; END IF;
 IF v_claim.expected_resolution='replacement' THEN RAISE EXCEPTION 'Replacement claims must be settled by receiving and inspecting replacement goods'; END IF;
 UPDATE private.whatsapp_supplier_claims SET status='settled',settlement_note=btrim(p_settlement_note),
 settled_at=now(),updated_at=now() WHERE id=v_claim.id;
 INSERT INTO private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,from_status,to_status,resolution_method,note,actor_user_id,request_id)
 VALUES(p_shop_id,v_claim.id,'settled','supplier_accepted','settled',v_claim.expected_resolution,btrim(p_settlement_note),p_actor_user_id,p_request_id);
 RETURN jsonb_build_object('success',true,'reference',v_claim.claim_reference,'status','settled',
 'resolution_method',v_claim.expected_resolution,'quantity_claimed',v_claim.quantity_claimed);
END;
$function$

CREATE OR REPLACE FUNCTION public.whatsapp_supplier_claim_snapshot(p_shop_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_result jsonb;
BEGIN
 IF p_shop_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.shops WHERE id=p_shop_id) THEN RAISE EXCEPTION 'A valid shop is required'; END IF;
 SELECT jsonb_build_object(
  'generated_at',now(),'shop_id',p_shop_id,
  'open_count',count(*) FILTER(WHERE c.status='open'),
  'accepted_count',count(*) FILTER(WHERE c.status='supplier_accepted'),
  'rejected_count',count(*) FILTER(WHERE c.status='supplier_rejected'),
  'settled_count',count(*) FILTER(WHERE c.status='settled'),
  'claims',COALESCE(jsonb_agg(jsonb_build_object(
   'reference',c.claim_reference,'supplier',s.supplier_name,'purchase_order',po.order_reference,
   'product',i.product_name_snapshot,'quantity_claimed',c.quantity_claimed,'reason',c.claim_reason,
   'status',c.status,'expected_resolution',c.expected_resolution,'created_at',c.created_at,
   'supplier_response_note',c.supplier_response_note,'settlement_note',c.settlement_note,
   'quantity_returned',COALESCE((SELECT sum(r.quantity_returned) FROM private.whatsapp_supplier_claim_returns r WHERE r.shop_id=c.shop_id AND r.claim_id=c.id),0),
   'replacement_good_units',COALESCE((SELECT sum(x.quantity_received-x.quantity_damaged) FROM private.whatsapp_supplier_claim_replacements x WHERE x.shop_id=c.shop_id AND x.claim_id=c.id),0),
   'replacement_damaged_units',COALESCE((SELECT sum(x.quantity_damaged) FROM private.whatsapp_supplier_claim_replacements x WHERE x.shop_id=c.shop_id AND x.claim_id=c.id),0)
  ) ORDER BY c.created_at DESC) FILTER(WHERE c.id IS NOT NULL),'[]'::jsonb),
  'read_only',true
 ) INTO v_result
 FROM private.whatsapp_supplier_claims c
 JOIN private.whatsapp_suppliers s ON s.id=c.supplier_id
 JOIN private.whatsapp_purchase_orders po ON po.id=c.purchase_order_id
 JOIN private.whatsapp_purchase_order_items i ON i.id=c.purchase_order_item_id
 WHERE c.shop_id=p_shop_id;
 RETURN v_result;
END;
$function$

REVOKE ALL ON FUNCTION public.whatsapp_return_supplier_claim_goods(uuid,text,bigint,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_receive_supplier_claim_replacement(uuid,text,text,bigint,bigint,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_return_supplier_claim_goods(uuid,text,bigint,text,uuid,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_receive_supplier_claim_replacement(uuid,text,text,bigint,bigint,text,uuid,uuid) TO service_role;
