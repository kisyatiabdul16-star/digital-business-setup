CREATE TABLE IF NOT EXISTS private.whatsapp_supplier_claims (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  claim_reference text NOT NULL,
  supplier_id uuid NOT NULL REFERENCES private.whatsapp_suppliers(id),
  purchase_order_id uuid NOT NULL REFERENCES private.whatsapp_purchase_orders(id),
  purchase_order_item_id uuid NOT NULL REFERENCES private.whatsapp_purchase_order_items(id),
  source_receipt_id uuid NOT NULL REFERENCES private.whatsapp_purchase_receipts(id),
  quantity_claimed bigint NOT NULL CHECK (quantity_claimed > 0),
  claim_reason text NOT NULL CHECK (length(btrim(claim_reason)) BETWEEN 3 AND 500),
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','supplier_accepted','supplier_rejected','settled')),
  expected_resolution text CHECK (expected_resolution IN ('replacement','refund','credit_note','no_recovery')),
  supplier_response_note text,
  settlement_note text,
  settled_at timestamptz,
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  request_id uuid NOT NULL,
  UNIQUE(shop_id,claim_reference),
  UNIQUE(shop_id,request_id)
);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_claims_shop_status_idx ON private.whatsapp_supplier_claims(shop_id,status,created_at DESC);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_claims_receipt_idx ON private.whatsapp_supplier_claims(shop_id,source_receipt_id);

CREATE TABLE IF NOT EXISTS private.whatsapp_supplier_claim_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  claim_id uuid NOT NULL REFERENCES private.whatsapp_supplier_claims(id) ON DELETE RESTRICT,
  event_type text NOT NULL CHECK (event_type IN ('opened','supplier_accepted','supplier_rejected','settled')),
  from_status text,
  to_status text NOT NULL,
  resolution_method text,
  note text,
  actor_user_id uuid,
  request_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(shop_id,request_id)
);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_claim_events_claim_idx ON private.whatsapp_supplier_claim_events(shop_id,claim_id,created_at DESC);
ALTER TABLE private.whatsapp_supplier_claims ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_supplier_claim_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.whatsapp_supplier_claims,private.whatsapp_supplier_claim_events FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON private.whatsapp_supplier_claims TO service_role;
GRANT SELECT,INSERT ON private.whatsapp_supplier_claim_events TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_open_supplier_claim(p_shop_id uuid, p_order_reference text, p_product_name text, p_quantity bigint, p_claim_reason text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_po private.whatsapp_purchase_orders%ROWTYPE;
 v_item private.whatsapp_purchase_order_items%ROWTYPE;
 v_receipt private.whatsapp_purchase_receipts%ROWTYPE;
 v_damaged bigint;
 v_claimed bigint;
 v_claim_id uuid;
 v_reference text;
BEGIN
 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 1000000000
 OR p_order_reference IS NULL OR length(btrim(p_order_reference)) NOT BETWEEN 3 AND 40
 OR p_product_name IS NULL OR length(btrim(p_product_name)) NOT BETWEEN 1 AND 200
 OR p_claim_reason IS NULL OR length(btrim(p_claim_reason)) NOT BETWEEN 3 AND 500 THEN
  RAISE EXCEPTION 'Invalid supplier claim request';
 END IF;
 IF EXISTS(SELECT 1 FROM private.whatsapp_supplier_claims WHERE shop_id=p_shop_id AND request_id=p_request_id) THEN
  SELECT id,claim_reference INTO v_claim_id,v_reference FROM private.whatsapp_supplier_claims
  WHERE shop_id=p_shop_id AND request_id=p_request_id;
  RETURN jsonb_build_object('success',true,'duplicate',true,'claim_id',v_claim_id,'reference',v_reference);
 END IF;
 SELECT * INTO v_po FROM private.whatsapp_purchase_orders
 WHERE shop_id=p_shop_id AND order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
 SELECT * INTO v_item FROM private.whatsapp_purchase_order_items
 WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id
 AND lower(btrim(product_name_snapshot))=lower(btrim(p_product_name)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Product not found in purchase order'; END IF;
 SELECT * INTO v_receipt FROM private.whatsapp_purchase_receipts
 WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id AND purchase_order_item_id=v_item.id
 AND quantity_damaged>0 ORDER BY received_at DESC,id DESC LIMIT 1 FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'No damaged inspected receipt found for this product'; END IF;
 v_damaged:=v_receipt.quantity_damaged;
 SELECT COALESCE(sum(quantity_claimed),0) INTO v_claimed
 FROM private.whatsapp_supplier_claims WHERE shop_id=p_shop_id
 AND source_receipt_id=v_receipt.id;
 IF p_quantity>v_damaged-v_claimed THEN
  RAISE EXCEPTION 'Claim quantity exceeds unclaimed damaged units';
 END IF;
 v_reference:='SC-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,8));
 INSERT INTO private.whatsapp_supplier_claims(
  shop_id,claim_reference,supplier_id,purchase_order_id,purchase_order_item_id,source_receipt_id,
  quantity_claimed,claim_reason,created_by,request_id
 ) VALUES (
  p_shop_id,v_reference,v_po.supplier_id,v_po.id,v_item.id,v_receipt.id,
  p_quantity,btrim(p_claim_reason),p_actor_user_id,p_request_id
 ) RETURNING id INTO v_claim_id;
 INSERT INTO private.whatsapp_supplier_claim_events(
  shop_id,claim_id,event_type,to_status,note,actor_user_id,request_id
 ) VALUES(p_shop_id,v_claim_id,'opened','open',btrim(p_claim_reason),p_actor_user_id,p_request_id);
 RETURN jsonb_build_object('success',true,'duplicate',false,'claim_id',v_claim_id,
  'reference',v_reference,'supplier', (SELECT supplier_name FROM private.whatsapp_suppliers WHERE id=v_po.supplier_id),
  'purchase_order',v_po.order_reference,'product',v_item.product_name_snapshot,
  'quantity_claimed',p_quantity,'remaining_damaged_units',v_damaged-v_claimed-p_quantity,'status','open');
END;
$function$

CREATE OR REPLACE FUNCTION public.whatsapp_respond_supplier_claim(p_shop_id uuid, p_claim_reference text, p_supplier_accepted boolean, p_resolution_method text, p_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_claim private.whatsapp_supplier_claims%ROWTYPE; v_status text; v_method text;
BEGIN
 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_claim_reference IS NULL
 OR p_supplier_accepted IS NULL OR p_resolution_method NOT IN ('replacement','refund','credit_note','no_recovery')
 OR p_note IS NULL OR length(btrim(p_note)) NOT BETWEEN 3 AND 500 THEN
  RAISE EXCEPTION 'Invalid supplier claim response';
 END IF;
 SELECT * INTO v_claim FROM private.whatsapp_supplier_claims
 WHERE shop_id=p_shop_id AND claim_reference=upper(btrim(p_claim_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Supplier claim not found'; END IF;
 IF EXISTS(SELECT 1 FROM private.whatsapp_supplier_claim_events WHERE shop_id=p_shop_id AND request_id=p_request_id) THEN
  RETURN jsonb_build_object('success',true,'duplicate',true,'reference',v_claim.claim_reference,'status',v_claim.status);
 END IF;
 IF v_claim.status<>'open' THEN RAISE EXCEPTION 'Only open claims can receive a supplier response'; END IF;
 IF p_supplier_accepted AND p_resolution_method='no_recovery' THEN RAISE EXCEPTION 'Accepted claims need replacement, refund, or credit note'; END IF;
 IF NOT p_supplier_accepted AND p_resolution_method<>'no_recovery' THEN RAISE EXCEPTION 'Rejected claims must use no_recovery'; END IF;
 v_status:=CASE WHEN p_supplier_accepted THEN 'supplier_accepted' ELSE 'supplier_rejected' END;
 v_method:=p_resolution_method;
 UPDATE private.whatsapp_supplier_claims SET status=v_status,expected_resolution=v_method,
 supplier_response_note=btrim(p_note),updated_at=now() WHERE id=v_claim.id;
 INSERT INTO private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,from_status,to_status,resolution_method,note,actor_user_id,request_id)
 VALUES(p_shop_id,v_claim.id,CASE WHEN p_supplier_accepted THEN 'supplier_accepted' ELSE 'supplier_rejected' END,
 'open',v_status,v_method,btrim(p_note),p_actor_user_id,p_request_id);
 RETURN jsonb_build_object('success',true,'reference',v_claim.claim_reference,'status',v_status,'expected_resolution',v_method);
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
   'supplier_response_note',c.supplier_response_note,'settlement_note',c.settlement_note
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

REVOKE ALL ON FUNCTION public.whatsapp_open_supplier_claim(uuid,text,text,bigint,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_respond_supplier_claim(uuid,text,boolean,text,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_settle_supplier_claim(uuid,text,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_supplier_claim_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_open_supplier_claim(uuid,text,text,bigint,text,uuid,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_respond_supplier_claim(uuid,text,boolean,text,text,uuid,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_settle_supplier_claim(uuid,text,text,uuid,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_supplier_claim_snapshot(uuid) TO service_role;
