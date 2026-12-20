-- Enforce active owner/manager identity at the final supplier and purchase-order mutation boundary.

-- Old service-role-only signatures are removed to avoid ambiguous PostgREST overloads.

CREATE OR REPLACE FUNCTION public.whatsapp_manager_context(p_sender_hash text)
 RETURNS TABLE(shop_id uuid, shop_name text, user_id uuid, operator_role text)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT s.id,s.shop_name,o.user_id,o.operator_role
  FROM private.whatsapp_merchant_operators AS o
  JOIN public.shops AS s ON s.id=o.shop_id
  WHERE o.sender_hash=p_sender_hash AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
   AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
  ORDER BY o.linked_at DESC LIMIT 1
$function$
;

CREATE OR REPLACE FUNCTION public.whatsapp_apply_supplier_credit_note(p_shop_id uuid, p_sender_hash text, p_invoice_reference text, p_claim_reference text, p_credit_note_number text, p_amount numeric, p_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_operator_role text;
 v_invoice private.whatsapp_supplier_invoices%rowtype;
 v_claim private.whatsapp_supplier_claims%rowtype;
 v_item private.whatsapp_purchase_order_items%rowtype;
 v_existing private.whatsapp_supplier_credit_notes%rowtype;
 v_existing_invoice_reference text;
 v_existing_claim_reference text;
 v_paid numeric(20,2);
 v_credits numeric(20,2);
 v_outstanding numeric(20,2);
 v_claim_credit_total numeric(20,2);
 v_claim_limit numeric(20,2);
 v_id uuid;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;
 SELECT o.operator_role INTO v_operator_role
 FROM private.whatsapp_merchant_operators o
 JOIN public.shops s ON s.id=o.shop_id
 WHERE o.shop_id=p_shop_id AND o.sender_hash=p_sender_hash
  AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
  AND o.operator_role IN ('owner','manager')
  AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
 LIMIT 1;
 IF v_operator_role IS NULL THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;

 if p_shop_id is null or p_request_id is null or p_invoice_reference is null or p_claim_reference is null
 or p_credit_note_number is null or length(btrim(p_credit_note_number)) not between 1 and 100
 or p_amount is null or p_amount<=0 or p_note is null or length(btrim(p_note)) not between 3 and 500
 then raise exception 'Invalid supplier credit note details'; end if;

 perform pg_advisory_xact_lock(hashtextextended(p_shop_id::text||':supplier-credit-note:'||p_request_id::text,0));

 select * into v_existing
 from private.whatsapp_supplier_credit_notes
 where shop_id=p_shop_id and request_id=p_request_id;

 if found then
  select invoice_reference into v_existing_invoice_reference
  from private.whatsapp_supplier_invoices where id=v_existing.invoice_id and shop_id=p_shop_id;
  select claim_reference into v_existing_claim_reference
  from private.whatsapp_supplier_claims where id=v_existing.claim_id and shop_id=p_shop_id;

  if v_existing_invoice_reference is distinct from upper(btrim(p_invoice_reference))
     or v_existing_claim_reference is distinct from upper(btrim(p_claim_reference))
     or v_existing.credit_note_number is distinct from btrim(p_credit_note_number)
     or v_existing.amount is distinct from p_amount
     or v_existing.note is distinct from btrim(p_note) then
    raise exception 'Request ID already used with different supplier credit note details';
  end if;

  return jsonb_build_object('success',true,'duplicate',true,
    'credit_note_number',v_existing.credit_note_number,'amount',v_existing.amount);
 end if;

 select * into v_invoice from private.whatsapp_supplier_invoices
 where shop_id=p_shop_id and invoice_reference=upper(btrim(p_invoice_reference)) for update;
 if not found then raise exception 'Supplier invoice not found'; end if;

 select * into v_claim from private.whatsapp_supplier_claims
 where shop_id=p_shop_id and claim_reference=upper(btrim(p_claim_reference)) for update;
 if not found or v_claim.supplier_id<>v_invoice.supplier_id
 or v_claim.purchase_order_id<>v_invoice.purchase_order_id
 or v_claim.expected_resolution<>'credit_note' or v_claim.status<>'supplier_accepted' then
  raise exception 'An accepted credit-note claim from the same supplier is required';
 end if;

 select * into v_item from private.whatsapp_purchase_order_items
 where id=v_claim.purchase_order_item_id and shop_id=p_shop_id;
 v_claim_limit:=v_claim.quantity_claimed*v_item.unit_cost;

 select coalesce(sum(amount),0) into v_claim_credit_total
 from private.whatsapp_supplier_credit_notes where shop_id=p_shop_id and claim_id=v_claim.id;
 if p_amount+v_claim_credit_total>v_claim_limit then raise exception 'Credit note exceeds the claimed goods value'; end if;

 select coalesce(sum(amount),0) into v_paid
 from private.whatsapp_supplier_invoice_payments where shop_id=p_shop_id and invoice_id=v_invoice.id;
 select coalesce(sum(amount),0) into v_credits
 from private.whatsapp_supplier_credit_notes where shop_id=p_shop_id and invoice_id=v_invoice.id;
 v_outstanding:=v_invoice.invoice_amount-v_paid-v_credits;
 if p_amount>v_outstanding then raise exception 'Credit note exceeds invoice outstanding balance'; end if;

 insert into private.whatsapp_supplier_credit_notes(
  shop_id,invoice_id,claim_id,credit_note_number,amount,currency,note,request_id,actor_user_id
 ) values (
  p_shop_id,v_invoice.id,v_claim.id,btrim(p_credit_note_number),p_amount,v_invoice.currency,btrim(p_note),p_request_id,p_actor_user_id
 ) returning id into v_id;

 update private.whatsapp_supplier_claims
 set status='settled',settlement_note='Credit note '||btrim(p_credit_note_number)||' recorded: '||btrim(p_note),
     settled_at=now(),updated_at=now()
 where id=v_claim.id;

 insert into private.whatsapp_supplier_claim_events(
  shop_id,claim_id,event_type,from_status,to_status,resolution_method,note,actor_user_id,request_id
 ) values (
  p_shop_id,v_claim.id,'settled','supplier_accepted','settled','credit_note',
  'Credit note '||btrim(p_credit_note_number)||' recorded: '||btrim(p_note),p_actor_user_id,p_request_id
 );

 return jsonb_build_object('success',true,'credit_note_number',btrim(p_credit_note_number),
  'amount',p_amount,'currency',v_invoice.currency,'invoice_reference',v_invoice.invoice_reference,
  'claim_reference',v_claim.claim_reference,'outstanding_after',v_outstanding-p_amount);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.whatsapp_create_purchase_order(p_shop_id uuid, p_sender_hash text, p_supplier_id uuid, p_product_id uuid, p_quantity bigint, p_unit_cost numeric, p_currency text DEFAULT 'TZS'::text, p_created_by uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_operator_role text; v_ref text; v_po uuid; v_product_name text;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;
 SELECT o.operator_role INTO v_operator_role
 FROM private.whatsapp_merchant_operators o
 JOIN public.shops s ON s.id=o.shop_id
 WHERE o.shop_id=p_shop_id AND o.sender_hash=p_sender_hash
  AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
  AND o.operator_role IN ('owner','manager')
  AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
 LIMIT 1;
 IF v_operator_role IS NULL THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;

 IF p_shop_id IS NULL OR p_supplier_id IS NULL OR p_product_id IS NULL THEN RAISE EXCEPTION 'Shop, supplier and product are required'; END IF;
 IF p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 1000000000 THEN RAISE EXCEPTION 'Invalid purchase quantity'; END IF;
 IF p_unit_cost IS NULL OR p_unit_cost NOT BETWEEN 0 AND 1000000000000 THEN RAISE EXCEPTION 'Invalid unit cost'; END IF;
 IF p_currency IS NULL OR p_currency !~ '^[A-Z]{3}$' THEN RAISE EXCEPTION 'Invalid currency'; END IF;
 SELECT name INTO v_product_name FROM public.products WHERE id=p_product_id AND shop_id=p_shop_id AND is_available=true;
 IF v_product_name IS NULL THEN RAISE EXCEPTION 'Product not found or unavailable'; END IF;
 IF NOT EXISTS(SELECT 1 FROM private.whatsapp_suppliers WHERE id=p_supplier_id AND shop_id=p_shop_id AND is_active=true) THEN RAISE EXCEPTION 'Supplier not found or inactive'; END IF;
 v_ref := 'PO-' || upper(substr(replace(gen_random_uuid()::text,'-',''),1,10));
 INSERT INTO private.whatsapp_purchase_orders(shop_id,supplier_id,order_reference,currency,created_by)
 VALUES(p_shop_id,p_supplier_id,v_ref,p_currency,p_created_by) RETURNING id INTO v_po;
 INSERT INTO private.whatsapp_purchase_order_items(shop_id,purchase_order_id,product_id,product_name_snapshot,quantity_ordered,unit_cost)
 VALUES(p_shop_id,v_po,p_product_id,v_product_name,p_quantity,p_unit_cost);
 RETURN jsonb_build_object('purchase_order_id',v_po,'order_reference',v_ref,'product_name',v_product_name,
  'quantity',p_quantity,'unit_cost',p_unit_cost,'total_cost',p_quantity*p_unit_cost,'currency',p_currency,'status','draft');
END; $function$
;

CREATE OR REPLACE FUNCTION public.whatsapp_create_purchase_order_by_name(p_shop_id uuid, p_sender_hash text, p_supplier_name text, p_product_name text, p_quantity bigint, p_unit_cost numeric, p_currency text DEFAULT 'TZS'::text, p_created_by uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_operator_role text; v_supplier uuid; v_product uuid;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;
 SELECT o.operator_role INTO v_operator_role
 FROM private.whatsapp_merchant_operators o
 JOIN public.shops s ON s.id=o.shop_id
 WHERE o.shop_id=p_shop_id AND o.sender_hash=p_sender_hash
  AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
  AND o.operator_role IN ('owner','manager')
  AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
 LIMIT 1;
 IF v_operator_role IS NULL THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;

 SELECT id INTO v_supplier FROM private.whatsapp_suppliers
 WHERE shop_id=p_shop_id AND is_active AND lower(supplier_name)=lower(btrim(p_supplier_name))
 ORDER BY created_at LIMIT 1;
 IF v_supplier IS NULL THEN RAISE EXCEPTION 'Supplier not found'; END IF;
 SELECT id INTO v_product FROM public.products
 WHERE shop_id=p_shop_id AND is_available AND lower(name)=lower(btrim(p_product_name))
 ORDER BY created_at DESC LIMIT 1;
 IF v_product IS NULL THEN RAISE EXCEPTION 'Product not found'; END IF;
 RETURN public.whatsapp_create_purchase_order(p_shop_id,p_sender_hash,v_supplier,v_product,p_quantity,p_unit_cost,p_currency,p_created_by);
END; $function$
;

CREATE OR REPLACE FUNCTION public.whatsapp_create_supplier(p_shop_id uuid, p_sender_hash text, p_supplier_name text, p_contact_phone text DEFAULT NULL::text, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_operator_role text; v_id uuid;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;
 SELECT o.operator_role INTO v_operator_role
 FROM private.whatsapp_merchant_operators o
 JOIN public.shops s ON s.id=o.shop_id
 WHERE o.shop_id=p_shop_id AND o.sender_hash=p_sender_hash
  AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
  AND o.operator_role IN ('owner','manager')
  AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
 LIMIT 1;
 IF v_operator_role IS NULL THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;

 IF p_shop_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.shops WHERE id=p_shop_id) THEN RAISE EXCEPTION 'Invalid shop'; END IF;
 IF p_supplier_name IS NULL OR length(btrim(p_supplier_name)) NOT BETWEEN 2 AND 120 THEN RAISE EXCEPTION 'Supplier name must be 2 to 120 characters'; END IF;
 IF p_contact_phone IS NOT NULL AND p_contact_phone !~ '^[0-9+(). -]{7,24}$' THEN RAISE EXCEPTION 'Invalid supplier phone'; END IF;
 IF p_notes IS NOT NULL AND length(p_notes)>500 THEN RAISE EXCEPTION 'Supplier notes too long'; END IF;
 INSERT INTO private.whatsapp_suppliers(shop_id,supplier_name,contact_phone,notes)
 VALUES(p_shop_id,btrim(p_supplier_name),NULLIF(btrim(p_contact_phone),''),NULLIF(btrim(p_notes),'')) RETURNING id INTO v_id;
 RETURN jsonb_build_object('supplier_id',v_id,'supplier_name',btrim(p_supplier_name),'created',true);
END; $function$
;

CREATE OR REPLACE FUNCTION public.whatsapp_receive_purchase_order(p_shop_id uuid, p_sender_hash text, p_order_reference text, p_product_name text, p_quantity bigint, p_location_name text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_operator_role text;
 v_po private.whatsapp_purchase_orders%rowtype;
 v_item private.whatsapp_purchase_order_items%rowtype;
 v_receipt private.whatsapp_purchase_receipts%rowtype;
 v_location_id uuid; v_remaining bigint; v_new_received bigint;
 v_total bigint; v_ordered_total bigint; v_on_hand bigint;
 v_receipt_id uuid; v_new_status text;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;
 SELECT o.operator_role INTO v_operator_role
 FROM private.whatsapp_merchant_operators o
 JOIN public.shops s ON s.id=o.shop_id
 WHERE o.shop_id=p_shop_id AND o.sender_hash=p_sender_hash
  AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
  AND o.operator_role IN ('owner','manager')
  AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
 LIMIT 1;
 IF v_operator_role IS NULL THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;

 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_quantity IS NULL OR p_quantity NOT BETWEEN 1 AND 1000000000
  OR p_order_reference IS NULL OR length(btrim(p_order_reference)) NOT BETWEEN 3 AND 40
  OR p_product_name IS NULL OR length(btrim(p_product_name)) NOT BETWEEN 1 AND 200
  OR p_location_name IS NULL OR length(btrim(p_location_name)) NOT BETWEEN 1 AND 120
 THEN RAISE EXCEPTION 'Invalid goods receipt request'; END IF;

 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp-purchase-receipt:'||p_request_id::text,0));

 SELECT * INTO v_receipt FROM private.whatsapp_purchase_receipts r
 WHERE r.shop_id=p_shop_id AND r.request_id=p_request_id FOR UPDATE;
 IF FOUND THEN
  IF v_receipt.variant_id IS NOT NULL
   OR v_receipt.quantity_received<>p_quantity OR v_receipt.quantity_damaged<>0
   OR v_receipt.quality_note IS NOT NULL
   OR NOT EXISTS(
    SELECT 1 FROM private.whatsapp_purchase_orders po
    JOIN private.whatsapp_purchase_order_items i ON i.id=v_receipt.purchase_order_item_id
      AND i.purchase_order_id=po.id AND i.shop_id=po.shop_id
    JOIN private.inventory_locations l ON l.id=v_receipt.location_id
    WHERE po.id=v_receipt.purchase_order_id AND po.shop_id=p_shop_id
      AND po.order_reference=upper(btrim(p_order_reference))
      AND lower(btrim(i.product_name_snapshot))=lower(btrim(p_product_name))
      AND i.variant_id IS NULL
      AND lower(btrim(l.name))=lower(btrim(p_location_name))
   ) THEN RAISE EXCEPTION 'Request ID already used with different goods receipt details'; END IF;
  RETURN jsonb_build_object('success',true,'duplicate',true,'receipt_id',v_receipt.id);
 END IF;

 IF EXISTS(SELECT 1 FROM private.inventory_movements m WHERE m.shop_id=p_shop_id AND m.request_id=p_request_id)
 THEN RAISE EXCEPTION 'Request ID already exists without matching receipt; submit a new request'; END IF;

 SELECT * INTO v_po FROM private.whatsapp_purchase_orders po
 WHERE po.shop_id=p_shop_id AND po.order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
 IF v_po.status NOT IN ('submitted','partially_received') THEN
  RAISE EXCEPTION 'Purchase order must be submitted before receiving goods'; END IF;

 SELECT * INTO v_item FROM private.whatsapp_purchase_order_items i
 WHERE i.shop_id=p_shop_id AND i.purchase_order_id=v_po.id
 AND lower(btrim(i.product_name_snapshot))=lower(btrim(p_product_name))
 AND i.variant_id IS NULL FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Non-variant product not found in purchase order'; END IF;

 v_remaining:=v_item.quantity_ordered-v_item.quantity_received;
 IF p_quantity>v_remaining THEN RAISE EXCEPTION 'Received quantity exceeds outstanding quantity'; END IF;

 SELECT l.id INTO v_location_id FROM private.inventory_locations l
 WHERE l.shop_id=p_shop_id AND l.is_active=true
 AND lower(btrim(l.name))=lower(btrim(p_location_name)) FOR UPDATE;
 IF v_location_id IS NULL THEN RAISE EXCEPTION 'Active inventory location not found'; END IF;

 INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled)
 VALUES(p_shop_id,v_item.product_id,true)
 ON CONFLICT(shop_id,product_id) DO UPDATE SET tracking_enabled=true,updated_at=now();

 INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand)
 VALUES(p_shop_id,v_location_id,v_item.product_id,0)
 ON CONFLICT(location_id,product_id) DO NOTHING;

 UPDATE private.inventory_balances SET on_hand=on_hand+p_quantity,updated_at=now()
 WHERE shop_id=p_shop_id AND location_id=v_location_id AND product_id=v_item.product_id
 RETURNING on_hand INTO v_on_hand;
 IF NOT FOUND THEN RAISE EXCEPTION 'Inventory balance could not be updated'; END IF;

 INSERT INTO private.whatsapp_purchase_receipts(
 shop_id,purchase_order_id,purchase_order_item_id,location_id,quantity_received,
 quantity_damaged,quality_status,request_id,actor_user_id
 ) VALUES(p_shop_id,v_po.id,v_item.id,v_location_id,p_quantity,0,'good',p_request_id,p_actor_user_id)
 RETURNING id INTO v_receipt_id;

 INSERT INTO private.inventory_movements(
 shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,
 reference_type,reference_id,request_id,actor_user_id,note
 ) VALUES(p_shop_id,v_location_id,v_item.product_id,'receive',p_quantity,p_quantity,
 'purchase_order',v_po.id,p_request_id,p_actor_user_id,
 'Goods received against purchase order '||v_po.order_reference||'; receipt '||v_receipt_id::text);

 v_new_received:=v_item.quantity_received+p_quantity;
 UPDATE private.whatsapp_purchase_order_items SET quantity_received=v_new_received WHERE id=v_item.id;
 SELECT coalesce(sum(i.quantity_received),0),coalesce(sum(i.quantity_ordered),0)
 INTO v_total,v_ordered_total FROM private.whatsapp_purchase_order_items i
 WHERE i.shop_id=p_shop_id AND i.purchase_order_id=v_po.id;
 v_new_status:=CASE WHEN v_total=v_ordered_total THEN 'received' ELSE 'partially_received' END;
 UPDATE private.whatsapp_purchase_orders SET status=v_new_status,
 received_at=CASE WHEN v_new_status='received' THEN now() ELSE received_at END,
 updated_at=now() WHERE id=v_po.id;

 RETURN jsonb_build_object('success',true,'duplicate',false,'receipt_id',v_receipt_id,
 'reference',v_po.order_reference,'product',v_item.product_name_snapshot,
 'quantity_received_now',p_quantity,'quantity_received_total',v_new_received,
 'quantity_ordered',v_item.quantity_ordered,'remaining',v_item.quantity_ordered-v_new_received,
 'location',p_location_name,'on_hand',v_on_hand,'status',v_new_status);
END;
$function$
;

CREATE OR REPLACE FUNCTION public.whatsapp_receive_purchase_order_inspected(p_shop_id uuid, p_sender_hash text, p_order_reference text, p_product_name text, p_quantity_received bigint, p_quantity_damaged bigint, p_location_name text, p_quality_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_operator_role text;
 v_po private.whatsapp_purchase_orders%rowtype;
 v_item private.whatsapp_purchase_order_items%rowtype;
 v_receipt private.whatsapp_purchase_receipts%rowtype;
 v_location_id uuid; v_remaining bigint; v_new_received bigint;
 v_total bigint; v_ordered_total bigint; v_on_hand bigint;
 v_receipt_id uuid; v_new_status text; v_good bigint; v_quality_status text;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;
 SELECT o.operator_role INTO v_operator_role
 FROM private.whatsapp_merchant_operators o
 JOIN public.shops s ON s.id=o.shop_id
 WHERE o.shop_id=p_shop_id AND o.sender_hash=p_sender_hash
  AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
  AND o.operator_role IN ('owner','manager')
  AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
 LIMIT 1;
 IF v_operator_role IS NULL THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;

 IF p_shop_id IS NULL OR p_request_id IS NULL
  OR p_quantity_received IS NULL OR p_quantity_received NOT BETWEEN 1 AND 1000000000
  OR p_quantity_damaged IS NULL OR p_quantity_damaged<0 OR p_quantity_damaged>p_quantity_received
  OR p_order_reference IS NULL OR length(btrim(p_order_reference)) NOT BETWEEN 3 AND 40
  OR p_product_name IS NULL OR length(btrim(p_product_name)) NOT BETWEEN 1 AND 200
  OR p_location_name IS NULL OR length(btrim(p_location_name)) NOT BETWEEN 1 AND 120
  OR (p_quality_note IS NOT NULL AND length(p_quality_note)>500)
 THEN RAISE EXCEPTION 'Invalid inspected goods receipt request'; END IF;

 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp-purchase-receipt:'||p_request_id::text,0));

 SELECT * INTO v_receipt FROM private.whatsapp_purchase_receipts r
 WHERE r.shop_id=p_shop_id AND r.request_id=p_request_id FOR UPDATE;
 IF FOUND THEN
  IF v_receipt.variant_id IS NOT NULL
   OR v_receipt.quantity_received<>p_quantity_received
   OR v_receipt.quantity_damaged<>p_quantity_damaged
   OR v_receipt.quality_note IS DISTINCT FROM nullif(btrim(p_quality_note),'')
   OR NOT EXISTS(
    SELECT 1 FROM private.whatsapp_purchase_orders po
    JOIN private.whatsapp_purchase_order_items i ON i.id=v_receipt.purchase_order_item_id
     AND i.purchase_order_id=po.id AND i.shop_id=po.shop_id
    JOIN private.inventory_locations l ON l.id=v_receipt.location_id
    WHERE po.id=v_receipt.purchase_order_id AND po.shop_id=p_shop_id
     AND po.order_reference=upper(btrim(p_order_reference))
     AND lower(btrim(i.product_name_snapshot))=lower(btrim(p_product_name))
     AND i.variant_id IS NULL
     AND lower(btrim(l.name))=lower(btrim(p_location_name))
   ) THEN RAISE EXCEPTION 'Request ID already used with different inspected receipt details'; END IF;
  RETURN jsonb_build_object('success',true,'duplicate',true,'receipt_id',v_receipt.id);
 END IF;

 IF EXISTS(SELECT 1 FROM private.inventory_movements m WHERE m.shop_id=p_shop_id AND m.request_id=p_request_id)
 THEN RAISE EXCEPTION 'Request ID already exists without matching receipt; submit a new request'; END IF;

 SELECT * INTO v_po FROM private.whatsapp_purchase_orders po
 WHERE po.shop_id=p_shop_id AND po.order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
 IF v_po.status NOT IN ('submitted','partially_received') THEN
  RAISE EXCEPTION 'Purchase order must be submitted before receiving goods'; END IF;

 SELECT * INTO v_item FROM private.whatsapp_purchase_order_items i
 WHERE i.shop_id=p_shop_id AND i.purchase_order_id=v_po.id
 AND lower(btrim(i.product_name_snapshot))=lower(btrim(p_product_name))
 AND i.variant_id IS NULL FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Non-variant product not found in purchase order'; END IF;

 v_remaining:=v_item.quantity_ordered-v_item.quantity_received;
 IF p_quantity_received>v_remaining THEN RAISE EXCEPTION 'Received quantity exceeds outstanding quantity'; END IF;

 SELECT l.id INTO v_location_id FROM private.inventory_locations l
 WHERE l.shop_id=p_shop_id AND l.is_active=true
 AND lower(btrim(l.name))=lower(btrim(p_location_name)) FOR UPDATE;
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
 shop_id,purchase_order_id,purchase_order_item_id,location_id,quantity_received,
 quantity_damaged,quality_status,quality_note,request_id,actor_user_id
 ) VALUES(p_shop_id,v_po.id,v_item.id,v_location_id,p_quantity_received,
 p_quantity_damaged,v_quality_status,nullif(btrim(p_quality_note),''),p_request_id,p_actor_user_id)
 RETURNING id INTO v_receipt_id;

 INSERT INTO private.inventory_movements(
 shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,delta_blocked,
 reference_type,reference_id,request_id,actor_user_id,note
 ) VALUES(p_shop_id,v_location_id,v_item.product_id,'receive',p_quantity_received,
 p_quantity_received,p_quantity_damaged,'purchase_order',v_po.id,p_request_id,p_actor_user_id,
 'Inspected receipt against PO '||v_po.order_reference||'; receipt '||v_receipt_id::text||
 '; good='||v_good::text||'; damaged='||p_quantity_damaged::text);

 v_new_received:=v_item.quantity_received+p_quantity_received;
 UPDATE private.whatsapp_purchase_order_items SET quantity_received=v_new_received WHERE id=v_item.id;
 SELECT coalesce(sum(i.quantity_received),0),coalesce(sum(i.quantity_ordered),0)
 INTO v_total,v_ordered_total FROM private.whatsapp_purchase_order_items i
 WHERE i.shop_id=p_shop_id AND i.purchase_order_id=v_po.id;
 v_new_status:=CASE WHEN v_total=v_ordered_total THEN 'received' ELSE 'partially_received' END;
 UPDATE private.whatsapp_purchase_orders SET status=v_new_status,
 received_at=CASE WHEN v_new_status='received' THEN now() ELSE received_at END,
 updated_at=now() WHERE id=v_po.id;

 RETURN jsonb_build_object('success',true,'duplicate',false,'receipt_id',v_receipt_id,
 'reference',v_po.order_reference,'product',v_item.product_name_snapshot,
 'quantity_received_now',p_quantity_received,'quantity_good_now',v_good,
 'quantity_damaged_now',p_quantity_damaged,'quality_status',v_quality_status,
 'quantity_received_total',v_new_received,'quantity_ordered',v_item.quantity_ordered,
 'remaining',v_item.quantity_ordered-v_new_received,'location',p_location_name,
 'on_hand',v_on_hand,'blocked_added',p_quantity_damaged,
 'available_after_receipt',(SELECT b.available FROM private.inventory_balances b
  WHERE b.shop_id=p_shop_id AND b.location_id=v_location_id AND b.product_id=v_item.product_id),
 'status',v_new_status);
END;
$function$
;

CREATE OR REPLACE FUNCTION public.whatsapp_record_supplier_invoice_payment(p_shop_id uuid, p_sender_hash text, p_invoice_reference text, p_amount numeric, p_payment_method text, p_payment_reference text, p_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_operator_role text;
 v_invoice private.whatsapp_supplier_invoices%rowtype;
 v_existing private.whatsapp_supplier_invoice_payments%rowtype;
 v_existing_invoice_reference text;
 v_paid numeric(20,2);
 v_credits numeric(20,2);
 v_outstanding numeric(20,2);
 v_payment_id uuid;
 v_payment_reference text;
 v_note text;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;
 SELECT o.operator_role INTO v_operator_role
 FROM private.whatsapp_merchant_operators o
 JOIN public.shops s ON s.id=o.shop_id
 WHERE o.shop_id=p_shop_id AND o.sender_hash=p_sender_hash
  AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
  AND o.operator_role IN ('owner','manager')
  AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
 LIMIT 1;
 IF v_operator_role IS NULL THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;

 if p_shop_id is null or p_request_id is null or p_invoice_reference is null
 or p_amount is null or p_amount<=0 or p_amount>9999999999999999
 or p_payment_method not in ('cash','bank_transfer','mobile_money','cheque','other')
 or (p_note is not null and length(btrim(p_note))>500)
 or (p_payment_method<>'cash' and (p_payment_reference is null or length(btrim(p_payment_reference)) not between 3 and 120))
 then raise exception 'Invalid supplier payment record'; end if;

 v_payment_reference:=nullif(btrim(p_payment_reference),'');
 v_note:=nullif(btrim(p_note),'');

 perform pg_advisory_xact_lock(hashtextextended(p_shop_id::text||':supplier-payment:'||p_request_id::text,0));

 select * into v_existing
 from private.whatsapp_supplier_invoice_payments
 where shop_id=p_shop_id and request_id=p_request_id;

 if found then
  select invoice_reference into v_existing_invoice_reference
  from private.whatsapp_supplier_invoices where id=v_existing.invoice_id and shop_id=p_shop_id;

  if v_existing_invoice_reference is distinct from upper(btrim(p_invoice_reference))
     or v_existing.amount is distinct from p_amount
     or v_existing.payment_method is distinct from p_payment_method
     or v_existing.payment_reference is distinct from v_payment_reference
     or v_existing.payment_note is distinct from v_note then
    raise exception 'Request ID already used with different supplier payment details';
  end if;

  return jsonb_build_object('success',true,'duplicate',true,
    'invoice_reference',v_existing_invoice_reference,'amount',v_existing.amount,'currency',v_existing.currency);
 end if;

 select * into v_invoice from private.whatsapp_supplier_invoices
 where shop_id=p_shop_id and invoice_reference=upper(btrim(p_invoice_reference)) for update;
 if not found then raise exception 'Supplier invoice not found'; end if;

 select coalesce(sum(amount),0) into v_paid
 from private.whatsapp_supplier_invoice_payments where shop_id=p_shop_id and invoice_id=v_invoice.id;
 select coalesce(sum(amount),0) into v_credits
 from private.whatsapp_supplier_credit_notes where shop_id=p_shop_id and invoice_id=v_invoice.id;
 v_outstanding:=v_invoice.invoice_amount-v_paid-v_credits;
 if p_amount>v_outstanding then raise exception 'Payment exceeds invoice outstanding balance'; end if;

 insert into private.whatsapp_supplier_invoice_payments(
  shop_id,invoice_id,amount,currency,payment_method,payment_reference,payment_note,request_id,actor_user_id
 ) values (
  p_shop_id,v_invoice.id,p_amount,v_invoice.currency,p_payment_method,v_payment_reference,v_note,p_request_id,p_actor_user_id
 ) returning id into v_payment_id;

 return jsonb_build_object('success',true,'invoice_reference',v_invoice.invoice_reference,'payment_id',v_payment_id,
  'payment_recorded',p_amount,'currency',v_invoice.currency,'paid_total',v_paid+p_amount,'credit_notes_total',v_credits,
  'outstanding',v_outstanding-p_amount,'payment_method',p_payment_method,'recording_only',true);
end;
$function$
;

CREATE OR REPLACE FUNCTION public.whatsapp_register_supplier_invoice(p_shop_id uuid, p_sender_hash text, p_order_reference text, p_supplier_invoice_number text, p_amount numeric, p_invoice_date date, p_due_date date, p_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_operator_role text;
 v_po private.whatsapp_purchase_orders%ROWTYPE;
 v_existing private.whatsapp_supplier_invoices%ROWTYPE;
 v_id uuid; v_ref text; v_currency text; v_note text;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;
 SELECT o.operator_role INTO v_operator_role
 FROM private.whatsapp_merchant_operators o
 JOIN public.shops s ON s.id=o.shop_id
 WHERE o.shop_id=p_shop_id AND o.sender_hash=p_sender_hash
  AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
  AND o.operator_role IN ('owner','manager')
  AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
 LIMIT 1;
 IF v_operator_role IS NULL THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;

 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_order_reference IS NULL
 OR length(btrim(p_order_reference)) NOT BETWEEN 1 AND 80
 OR p_supplier_invoice_number IS NULL OR length(btrim(p_supplier_invoice_number)) NOT BETWEEN 1 AND 100
 OR p_amount IS NULL OR p_amount<=0 OR p_amount>9999999999999999
 OR p_invoice_date IS NULL OR (p_due_date IS NOT NULL AND p_due_date<p_invoice_date)
 OR (p_note IS NOT NULL AND length(btrim(p_note))>500)
 THEN RAISE EXCEPTION 'Invalid supplier invoice details'; END IF;

 v_note:=nullif(btrim(coalesce(p_note,'')),'');
 PERFORM pg_advisory_xact_lock(hashtextextended(p_shop_id::text||':supplier-invoice-register:'||p_request_id::text,0));

 SELECT * INTO v_po FROM private.whatsapp_purchase_orders
 WHERE shop_id=p_shop_id AND upper(order_reference)=upper(btrim(p_order_reference))
 FOR UPDATE;
 IF NOT FOUND OR v_po.status NOT IN ('submitted','partially_received','received') THEN
  RAISE EXCEPTION 'A submitted purchase order is required before registering its invoice';
 END IF;

 SELECT * INTO v_existing FROM private.whatsapp_supplier_invoices
 WHERE shop_id=p_shop_id AND request_id=p_request_id;
 IF FOUND THEN
  IF v_existing.purchase_order_id IS DISTINCT FROM v_po.id
   OR v_existing.supplier_id IS DISTINCT FROM v_po.supplier_id
   OR v_existing.supplier_invoice_number IS DISTINCT FROM btrim(p_supplier_invoice_number)
   OR v_existing.invoice_amount IS DISTINCT FROM p_amount
   OR v_existing.invoice_date IS DISTINCT FROM p_invoice_date
   OR v_existing.due_date IS DISTINCT FROM p_due_date
   OR v_existing.invoice_note IS DISTINCT FROM v_note
   OR v_existing.actor_user_id IS DISTINCT FROM p_actor_user_id
  THEN RAISE EXCEPTION 'Request ID already used with different supplier invoice details'; END IF;
  RETURN jsonb_build_object('success',true,'duplicate',true,'reference',v_existing.invoice_reference,
   'invoice_number',v_existing.supplier_invoice_number,'amount',v_existing.invoice_amount,
   'currency',v_existing.currency,'due_date',v_existing.due_date,'status',v_existing.status);
 END IF;

 IF EXISTS(SELECT 1 FROM private.whatsapp_supplier_invoices
  WHERE shop_id=p_shop_id AND supplier_id=v_po.supplier_id
   AND lower(supplier_invoice_number)=lower(btrim(p_supplier_invoice_number)))
 THEN RAISE EXCEPTION 'Supplier invoice number already exists for this supplier'; END IF;

 v_id:=gen_random_uuid();
 v_ref:='SI-'||substr(upper(replace(v_id::text,'-','')),1,8);
 INSERT INTO private.whatsapp_supplier_invoices(
  id,shop_id,supplier_id,purchase_order_id,invoice_reference,supplier_invoice_number,
  invoice_amount,currency,invoice_date,due_date,invoice_note,request_id,actor_user_id
 ) VALUES(v_id,p_shop_id,v_po.supplier_id,v_po.id,v_ref,btrim(p_supplier_invoice_number),
  p_amount,v_po.currency,p_invoice_date,p_due_date,v_note,p_request_id,p_actor_user_id)
 RETURNING currency INTO v_currency;
 RETURN jsonb_build_object('success',true,'reference',v_ref,
  'supplier_invoice_number',btrim(p_supplier_invoice_number),'amount',p_amount,
  'currency',v_currency,'due_date',p_due_date,'status','unpaid');
END;
$function$
;

CREATE OR REPLACE FUNCTION public.whatsapp_set_purchase_order_commitment(p_shop_id uuid, p_sender_hash text, p_order_reference text, p_expected_delivery_date date, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_operator_role text; v_po private.whatsapp_purchase_orders%ROWTYPE;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;
 SELECT o.operator_role INTO v_operator_role
 FROM private.whatsapp_merchant_operators o
 JOIN public.shops s ON s.id=o.shop_id
 WHERE o.shop_id=p_shop_id AND o.sender_hash=p_sender_hash
  AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
  AND o.operator_role IN ('owner','manager')
  AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
 LIMIT 1;
 IF v_operator_role IS NULL THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;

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
;

CREATE OR REPLACE FUNCTION public.whatsapp_submit_purchase_order(p_shop_id uuid, p_sender_hash text, p_order_reference text, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_operator_role text; v_po private.whatsapp_purchase_orders%ROWTYPE;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;
 SELECT o.operator_role INTO v_operator_role
 FROM private.whatsapp_merchant_operators o
 JOIN public.shops s ON s.id=o.shop_id
 WHERE o.shop_id=p_shop_id AND o.sender_hash=p_sender_hash
  AND o.status='active' AND o.revoked_at IS NULL AND s.status='active'
  AND o.operator_role IN ('owner','manager')
  AND (o.operator_role <> 'owner' OR o.user_id = s.owner_id)
 LIMIT 1;
 IF v_operator_role IS NULL THEN
  RAISE EXCEPTION 'Active owner or manager required';
 END IF;

 SELECT * INTO v_po FROM private.whatsapp_purchase_orders WHERE shop_id=p_shop_id AND order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
 IF v_po.status<>'draft' THEN RAISE EXCEPTION 'Only draft purchase orders can be submitted'; END IF;
 IF v_po.approval_status<>'approved' THEN RAISE EXCEPTION 'Purchase order approval required before submission'; END IF;
 UPDATE private.whatsapp_purchase_orders SET status='submitted',submitted_at=now(),updated_at=now() WHERE id=v_po.id;
 RETURN jsonb_build_object('success',true,'reference',v_po.order_reference,'status','submitted','approval_status',v_po.approval_status);
END;
$function$
;

DROP FUNCTION IF EXISTS public.whatsapp_create_purchase_order_by_name(uuid,text,text,bigint,numeric,text,uuid);

DROP FUNCTION IF EXISTS public.whatsapp_create_purchase_order(uuid,uuid,uuid,bigint,numeric,text,uuid);

DROP FUNCTION IF EXISTS public.whatsapp_apply_supplier_credit_note(uuid,text,text,text,numeric,text,uuid,uuid);

DROP FUNCTION IF EXISTS public.whatsapp_create_supplier(uuid,text,text,text);

DROP FUNCTION IF EXISTS public.whatsapp_receive_purchase_order(uuid,text,text,bigint,text,uuid,uuid);

DROP FUNCTION IF EXISTS public.whatsapp_receive_purchase_order_inspected(uuid,text,text,bigint,bigint,text,text,uuid,uuid);

DROP FUNCTION IF EXISTS public.whatsapp_record_supplier_invoice_payment(uuid,text,numeric,text,text,text,uuid,uuid);

DROP FUNCTION IF EXISTS public.whatsapp_register_supplier_invoice(uuid,text,text,numeric,date,date,text,uuid,uuid);

DROP FUNCTION IF EXISTS public.whatsapp_set_purchase_order_commitment(uuid,text,date,uuid);

DROP FUNCTION IF EXISTS public.whatsapp_submit_purchase_order(uuid,text,uuid);

REVOKE ALL ON FUNCTION public.whatsapp_apply_supplier_credit_note(uuid,text,text,text,text,numeric,text,uuid,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_apply_supplier_credit_note(uuid,text,text,text,text,numeric,text,uuid,uuid) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_create_purchase_order(uuid,text,uuid,uuid,bigint,numeric,text,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_create_purchase_order(uuid,text,uuid,uuid,bigint,numeric,text,uuid) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_create_purchase_order_by_name(uuid,text,text,text,bigint,numeric,text,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_create_purchase_order_by_name(uuid,text,text,text,bigint,numeric,text,uuid) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_create_supplier(uuid,text,text,text,text) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_create_supplier(uuid,text,text,text,text) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_receive_purchase_order(uuid,text,text,text,bigint,text,uuid,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_receive_purchase_order(uuid,text,text,text,bigint,text,uuid,uuid) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_receive_purchase_order_inspected(uuid,text,text,text,bigint,bigint,text,text,uuid,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_receive_purchase_order_inspected(uuid,text,text,text,bigint,bigint,text,text,uuid,uuid) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_record_supplier_invoice_payment(uuid,text,text,numeric,text,text,text,uuid,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_record_supplier_invoice_payment(uuid,text,text,numeric,text,text,text,uuid,uuid) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_register_supplier_invoice(uuid,text,text,text,numeric,date,date,text,uuid,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_register_supplier_invoice(uuid,text,text,text,numeric,date,date,text,uuid,uuid) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_set_purchase_order_commitment(uuid,text,text,date,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_set_purchase_order_commitment(uuid,text,text,date,uuid) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_submit_purchase_order(uuid,text,text,uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_submit_purchase_order(uuid,text,text,uuid) TO service_role;



-- Keep the operator identity and invitation helpers service-role-only.
REVOKE ALL ON FUNCTION public.whatsapp_manager_context(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_context(text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_manager_create_operator_invite(text,text,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_create_operator_invite(text,text,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_complete_operator_invite(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_complete_operator_invite(text,text) TO service_role;
