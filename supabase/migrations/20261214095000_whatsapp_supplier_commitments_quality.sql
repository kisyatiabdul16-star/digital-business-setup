-- Supplier delivery commitments, inspected goods receipts, and evidence-based supplier scoring.
ALTER TABLE private.whatsapp_purchase_orders
  ADD COLUMN IF NOT EXISTS expected_delivery_date date;

ALTER TABLE private.whatsapp_purchase_receipts
  ADD COLUMN IF NOT EXISTS quantity_damaged bigint NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS quality_status text NOT NULL DEFAULT 'good',
  ADD COLUMN IF NOT EXISTS quality_note text;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname='whatsapp_purchase_receipts_damaged_qty_check') THEN
    ALTER TABLE private.whatsapp_purchase_receipts ADD CONSTRAINT whatsapp_purchase_receipts_damaged_qty_check
      CHECK (quantity_damaged >= 0 AND quantity_damaged <= quantity_received);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname='whatsapp_purchase_receipts_quality_status_check') THEN
    ALTER TABLE private.whatsapp_purchase_receipts ADD CONSTRAINT whatsapp_purchase_receipts_quality_status_check
      CHECK (quality_status IN ('good','partially_damaged','damaged'));
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.whatsapp_set_purchase_order_commitment(p_shop_id uuid, p_order_reference text, p_expected_delivery_date date, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_po private.whatsapp_purchase_orders%ROWTYPE;
BEGIN
  IF p_shop_id IS NULL OR p_order_reference IS NULL OR p_expected_delivery_date IS NULL
     OR p_expected_delivery_date < CURRENT_DATE OR p_expected_delivery_date > CURRENT_DATE + 365 THEN
    RAISE EXCEPTION 'Invalid supplier delivery commitment';
  END IF;
  SELECT * INTO v_po FROM private.whatsapp_purchase_orders
   WHERE shop_id=p_shop_id AND order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
  IF v_po.status NOT IN ('submitted','partially_received') THEN
    RAISE EXCEPTION 'Commitment can only be set for submitted purchase orders';
  END IF;
  UPDATE private.whatsapp_purchase_orders
    SET expected_delivery_date=p_expected_delivery_date,updated_at=now()
    WHERE id=v_po.id;
  RETURN jsonb_build_object('success',true,'reference',v_po.order_reference,
    'expected_delivery_date',p_expected_delivery_date,'status',v_po.status);
END;
$function$

REVOKE ALL ON FUNCTION public.whatsapp_set_purchase_order_commitment(uuid,text,date,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_set_purchase_order_commitment(uuid,text,date,uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_receive_purchase_order_inspected(p_shop_id uuid, p_order_reference text, p_product_name text, p_quantity_received bigint, p_quantity_damaged bigint, p_location_name text, p_quality_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_po private.whatsapp_purchase_orders%ROWTYPE;
  v_item private.whatsapp_purchase_order_items%ROWTYPE;
  v_location_id uuid;
  v_remaining bigint;
  v_new_received bigint;
  v_total bigint;
  v_ordered_total bigint;
  v_receipt_id uuid;
  v_on_hand bigint;
  v_new_status text;
  v_good bigint;
  v_quality_status text;
BEGIN
  IF p_shop_id IS NULL OR p_request_id IS NULL
     OR p_quantity_received IS NULL OR p_quantity_received NOT BETWEEN 1 AND 1000000000
     OR p_quantity_damaged IS NULL OR p_quantity_damaged < 0 OR p_quantity_damaged > p_quantity_received
     OR p_order_reference IS NULL OR length(btrim(p_order_reference)) NOT BETWEEN 3 AND 40
     OR p_product_name IS NULL OR length(btrim(p_product_name)) NOT BETWEEN 1 AND 200
     OR p_location_name IS NULL OR length(btrim(p_location_name)) NOT BETWEEN 1 AND 120
     OR (p_quality_note IS NOT NULL AND length(p_quality_note)>500) THEN
    RAISE EXCEPTION 'Invalid inspected goods receipt request';
  END IF;

  IF EXISTS(SELECT 1 FROM private.whatsapp_purchase_receipts WHERE shop_id=p_shop_id AND request_id=p_request_id) THEN
    SELECT id INTO v_receipt_id FROM private.whatsapp_purchase_receipts
      WHERE shop_id=p_shop_id AND request_id=p_request_id;
    RETURN jsonb_build_object('success',true,'duplicate',true,'receipt_id',v_receipt_id);
  END IF;

  SELECT * INTO v_po FROM private.whatsapp_purchase_orders
    WHERE shop_id=p_shop_id AND order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
  IF v_po.status NOT IN ('submitted','partially_received') THEN
    RAISE EXCEPTION 'Purchase order must be submitted before receiving goods';
  END IF;

  SELECT * INTO v_item FROM private.whatsapp_purchase_order_items
    WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id
      AND lower(btrim(product_name_snapshot))=lower(btrim(p_product_name)) FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found in purchase order'; END IF;

  v_remaining:=v_item.quantity_ordered-v_item.quantity_received;
  IF p_quantity_received>v_remaining THEN RAISE EXCEPTION 'Received quantity exceeds outstanding quantity'; END IF;

  SELECT id INTO v_location_id FROM private.inventory_locations
    WHERE shop_id=p_shop_id AND is_active=true
      AND lower(btrim(name))=lower(btrim(p_location_name)) FOR UPDATE;
  IF v_location_id IS NULL THEN RAISE EXCEPTION 'Active inventory location not found'; END IF;

  v_good:=p_quantity_received-p_quantity_damaged;
  v_quality_status:=CASE WHEN p_quantity_damaged=0 THEN 'good'
    WHEN v_good=0 THEN 'damaged' ELSE 'partially_damaged' END;

  INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled)
    VALUES(p_shop_id,v_item.product_id,true)
    ON CONFLICT(shop_id,product_id) DO UPDATE SET tracking_enabled=true,updated_at=now();

  INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand,blocked)
    VALUES(p_shop_id,v_location_id,v_item.product_id,0,0)
    ON CONFLICT(location_id,product_id) DO NOTHING;

  UPDATE private.inventory_balances
    SET on_hand=on_hand+p_quantity_received,blocked=blocked+p_quantity_damaged,updated_at=now()
    WHERE shop_id=p_shop_id AND location_id=v_location_id AND product_id=v_item.product_id
    RETURNING on_hand INTO v_on_hand;
  IF NOT FOUND THEN RAISE EXCEPTION 'Inventory balance could not be updated'; END IF;

  INSERT INTO private.whatsapp_purchase_receipts(
    shop_id,purchase_order_id,purchase_order_item_id,location_id,
    quantity_received,quantity_damaged,quality_status,quality_note,
    request_id,actor_user_id
  ) VALUES(
    p_shop_id,v_po.id,v_item.id,v_location_id,
    p_quantity_received,p_quantity_damaged,v_quality_status,NULLIF(btrim(p_quality_note),''),
    p_request_id,p_actor_user_id
  ) RETURNING id INTO v_receipt_id;

  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,movement_type,quantity,
    delta_on_hand,delta_blocked,reference_type,reference_id,request_id,actor_user_id,note
  ) VALUES(
    p_shop_id,v_location_id,v_item.product_id,'receive_inspected',p_quantity_received,
    p_quantity_received,p_quantity_damaged,'purchase_order',v_po.id,p_request_id,p_actor_user_id,
    'Inspected receipt against PO '||v_po.order_reference||'; receipt '||v_receipt_id::text||
    '; good='||v_good::text||'; damaged='||p_quantity_damaged::text
  );

  v_new_received:=v_item.quantity_received+p_quantity_received;
  UPDATE private.whatsapp_purchase_order_items
    SET quantity_received=v_new_received WHERE id=v_item.id;

  SELECT COALESCE(sum(quantity_received),0),COALESCE(sum(quantity_ordered),0)
    INTO v_total,v_ordered_total
    FROM private.whatsapp_purchase_order_items
    WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id;

  v_new_status:=CASE WHEN v_total=v_ordered_total THEN 'received' ELSE 'partially_received' END;
  UPDATE private.whatsapp_purchase_orders
    SET status=v_new_status,
      received_at=CASE WHEN v_new_status='received' THEN now() ELSE received_at END,
      updated_at=now()
    WHERE id=v_po.id;

  RETURN jsonb_build_object(
    'success',true,'duplicate',false,'receipt_id',v_receipt_id,
    'reference',v_po.order_reference,'product',v_item.product_name_snapshot,
    'quantity_received_now',p_quantity_received,'quantity_good_now',v_good,
    'quantity_damaged_now',p_quantity_damaged,'quality_status',v_quality_status,
    'quantity_received_total',v_new_received,'quantity_ordered',v_item.quantity_ordered,
    'remaining',v_item.quantity_ordered-v_new_received,'location',p_location_name,
    'on_hand',v_on_hand,'blocked_added',p_quantity_damaged,
    'available_after_receipt',(SELECT available FROM private.inventory_balances
      WHERE shop_id=p_shop_id AND location_id=v_location_id AND product_id=v_item.product_id),
    'status',v_new_status
  );
END;
$function$

REVOKE ALL ON FUNCTION public.whatsapp_receive_purchase_order_inspected(uuid,text,text,bigint,bigint,text,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_receive_purchase_order_inspected(uuid,text,text,bigint,bigint,text,text,uuid,uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_supplier_performance_snapshot(p_shop_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_result jsonb;
BEGIN
 IF p_shop_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.shops s WHERE s.id=p_shop_id) THEN
   RAISE EXCEPTION 'A valid shop is required';
 END IF;
 WITH item_totals AS (
  SELECT shop_id,purchase_order_id,COALESCE(SUM(quantity_ordered),0)::bigint ordered_units,
   COALESCE(SUM(quantity_received),0)::bigint received_units
  FROM private.whatsapp_purchase_order_items WHERE shop_id=p_shop_id GROUP BY shop_id,purchase_order_id
 ), receipt_totals AS (
  SELECT shop_id,purchase_order_id,COALESCE(SUM(quantity_damaged),0)::bigint damaged_units,
   COALESCE(SUM(quantity_received),0)::bigint inspected_units
  FROM private.whatsapp_purchase_receipts WHERE shop_id=p_shop_id GROUP BY shop_id,purchase_order_id
 ), po_stats AS (
  SELECT po.id,po.supplier_id,po.status,po.submitted_at,po.received_at,po.expected_delivery_date,
   COALESCE(it.ordered_units,0)::bigint ordered_units,
   COALESCE(it.received_units,0)::bigint received_units,
   COALESCE(rt.damaged_units,0)::bigint damaged_units,
   COALESCE(rt.inspected_units,0)::bigint inspected_units
  FROM private.whatsapp_purchase_orders po
  LEFT JOIN item_totals it ON it.shop_id=po.shop_id AND it.purchase_order_id=po.id
  LEFT JOIN receipt_totals rt ON rt.shop_id=po.shop_id AND rt.purchase_order_id=po.id
  WHERE po.shop_id=p_shop_id AND po.status<>'cancelled'
 ), supplier_rollup AS (
  SELECT s.id supplier_id,s.supplier_name,
   COUNT(p.id)::integer purchase_orders,
   COUNT(p.id) FILTER(WHERE p.status='received')::integer completed_orders,
   COUNT(p.id) FILTER(WHERE p.status IN ('submitted','partially_received'))::integer open_orders,
   COALESCE(SUM(p.ordered_units),0)::bigint ordered_units,
   COALESCE(SUM(p.received_units),0)::bigint received_units,
   COALESCE(SUM(p.ordered_units-p.received_units),0)::bigint outstanding_units,
   COALESCE(SUM(p.damaged_units),0)::bigint damaged_units,
   COALESCE(SUM(p.inspected_units),0)::bigint inspected_units,
   CASE WHEN SUM(p.ordered_units)>0 THEN ROUND(100.0*SUM(p.received_units)/SUM(p.ordered_units),1) END fill_rate_percent,
   CASE WHEN SUM(p.inspected_units)>0 THEN ROUND(100.0*SUM(p.damaged_units)/SUM(p.inspected_units),1) END damaged_rate_percent,
   COUNT(p.id) FILTER(WHERE p.status='received' AND p.expected_delivery_date IS NOT NULL)::integer promised_orders_completed,
   COUNT(p.id) FILTER(WHERE p.status='received' AND p.expected_delivery_date IS NOT NULL AND p.received_at::date<=p.expected_delivery_date)::integer on_time_completed_orders,
   COUNT(p.id) FILTER(WHERE p.status='received' AND p.expected_delivery_date IS NOT NULL AND p.received_at::date>p.expected_delivery_date)::integer late_completed_orders,
   COUNT(p.id) FILTER(WHERE p.status IN ('submitted','partially_received') AND p.expected_delivery_date<CURRENT_DATE)::integer overdue_open_orders,
   AVG(EXTRACT(EPOCH FROM (p.received_at-p.submitted_at))/86400)
     FILTER(WHERE p.status='received' AND p.received_at IS NOT NULL AND p.submitted_at IS NOT NULL) average_completion_days,
   MAX(p.submitted_at) last_submitted_at
  FROM private.whatsapp_suppliers s LEFT JOIN po_stats p ON p.supplier_id=s.id
  WHERE s.shop_id=p_shop_id GROUP BY s.id,s.supplier_name
 )
 SELECT pg_catalog.jsonb_build_object(
  'generated_at',pg_catalog.now(),'shop_id',p_shop_id,'supplier_count',COUNT(*),
  'suppliers',COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
   'supplier',supplier_name,'purchase_orders',purchase_orders,'completed_orders',completed_orders,
   'open_orders',open_orders,'ordered_units',ordered_units,'received_units',received_units,
   'outstanding_units',outstanding_units,'fill_rate_percent',fill_rate_percent,
   'damaged_units',damaged_units,'inspected_units',inspected_units,'damaged_rate_percent',damaged_rate_percent,
   'promised_orders_completed',promised_orders_completed,
   'on_time_completed_orders',on_time_completed_orders,'late_completed_orders',late_completed_orders,
   'on_time_delivery_rate_percent',CASE WHEN promised_orders_completed>0 THEN ROUND(100.0*on_time_completed_orders/promised_orders_completed,1) END,
   'overdue_open_orders',overdue_open_orders,
   'average_completion_days',CASE WHEN average_completion_days IS NULL THEN NULL ELSE ROUND(average_completion_days::numeric,1) END,
   'last_submitted_at',last_submitted_at,
   'evidence_level','purchase_order_commitment_and_inspected_receipt_records'
  ) ORDER BY purchase_orders DESC,supplier_name),'[]'::jsonb),
  'limitations',pg_catalog.jsonb_build_array(
   'On-time rate includes only completed POs with a recorded promised delivery date.',
   'Damaged rate includes only quantities recorded through inspected goods receipt.',
   'Legacy receipts created before inspection tracking default to zero recorded damaged units and should not be interpreted as independently inspected.'
  ),'read_only',true
 ) INTO v_result FROM supplier_rollup;
 RETURN v_result;
END; $function$

REVOKE ALL ON FUNCTION public.whatsapp_supplier_performance_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_supplier_performance_snapshot(uuid) TO service_role;
