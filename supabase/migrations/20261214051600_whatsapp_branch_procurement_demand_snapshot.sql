CREATE OR REPLACE FUNCTION public.whatsapp_branch_purchase_request_snapshot(p_shop_id uuid,p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_role text;
BEGIN
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators
 WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active merchant operator required'; END IF;
 RETURN jsonb_build_object(
  'pending_count',(SELECT count(*) FROM private.whatsapp_branch_purchase_requests r
   WHERE r.shop_id=p_shop_id AND r.status='submitted'
    AND (v_role IN ('owner','manager') OR EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access a
     WHERE a.shop_id=r.shop_id AND a.location_id=r.location_id AND a.sender_hash=p_sender_hash))),
  'requests',COALESCE((SELECT jsonb_agg(x.payload ORDER BY x.created_at DESC) FROM (
   SELECT r.created_at,jsonb_build_object('reference',r.request_reference,'location',l.name,'status',r.status,
    'currency',r.currency,'reason',r.reason,'requester_role',r.requester_role,'created_at',r.created_at,
    'estimated_total',tot.amount,'items',tot.items) payload
   FROM private.whatsapp_branch_purchase_requests r
   JOIN private.inventory_locations l ON l.shop_id=r.shop_id AND l.id=r.location_id
   CROSS JOIN LATERAL (SELECT COALESCE(sum(i.quantity_requested*i.estimated_unit_cost),0) amount,
    COALESCE(jsonb_agg(jsonb_build_object('product',i.product_name_snapshot,'quantity',i.quantity_requested,
     'estimated_unit_cost',i.estimated_unit_cost) ORDER BY i.product_name_snapshot),'[]'::jsonb) items
    FROM private.whatsapp_branch_purchase_request_items i WHERE i.shop_id=r.shop_id AND i.request_id=r.id) tot
   WHERE r.shop_id=p_shop_id AND r.status IN ('submitted','approved')
    AND (v_role IN ('owner','manager') OR EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access a
     WHERE a.shop_id=r.shop_id AND a.location_id=r.location_id AND a.sender_hash=p_sender_hash))
   ORDER BY r.created_at DESC LIMIT 30
  ) x),'[]'::jsonb),
  'aggregated_demand',COALESCE((SELECT jsonb_agg(jsonb_build_object('product',d.product_name,'currency',d.currency,
   'requested_units',d.requested_units,'estimated_value',d.estimated_value,'locations',d.locations) ORDER BY d.product_name,d.currency)
   FROM (SELECT z.product_name,z.currency,sum(z.requested_units) requested_units,sum(z.estimated_value) estimated_value,
    jsonb_agg(jsonb_build_object('location',z.location_name,'quantity',z.requested_units,
     'available_stock',z.available_stock,'net_gap',greatest(z.requested_units-z.available_stock,0)) ORDER BY z.location_name) locations
    FROM (SELECT i.product_id,i.product_name_snapshot product_name,r.currency,r.location_id,l.name location_name,
     sum(i.quantity_requested) requested_units,sum(i.quantity_requested*i.estimated_unit_cost) estimated_value,
     greatest(COALESCE(max(b.available),max(b.on_hand-b.reserved-b.blocked),0),0) available_stock
     FROM private.whatsapp_branch_purchase_requests r
     JOIN private.whatsapp_branch_purchase_request_items i ON i.shop_id=r.shop_id AND i.request_id=r.id
     JOIN private.inventory_locations l ON l.shop_id=r.shop_id AND l.id=r.location_id
     LEFT JOIN private.inventory_balances b ON b.shop_id=r.shop_id AND b.location_id=r.location_id AND b.product_id=i.product_id
     WHERE r.shop_id=p_shop_id AND r.status IN ('submitted','approved')
      AND (v_role IN ('owner','manager') OR EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access a
       WHERE a.shop_id=r.shop_id AND a.location_id=r.location_id AND a.sender_hash=p_sender_hash))
     GROUP BY i.product_id,i.product_name_snapshot,r.currency,r.location_id,l.name
     ORDER BY i.product_name_snapshot,l.name LIMIT 100) z
    GROUP BY z.product_name,z.currency) d),'[]'::jsonb),
  'assignments',CASE WHEN v_role IN ('owner','manager') THEN COALESCE((SELECT jsonb_agg(x.payload ORDER BY x.staff_name,x.location_name)
   FROM (SELECT COALESCE(o.display_name,'Staff') staff_name,l.name location_name,
    jsonb_build_object('staff_name',COALESCE(o.display_name,'Staff'),'location',l.name) payload
    FROM private.whatsapp_operator_location_access a
    JOIN private.whatsapp_merchant_operators o ON o.shop_id=a.shop_id AND o.sender_hash=a.sender_hash
    JOIN private.inventory_locations l ON l.shop_id=a.shop_id AND l.id=a.location_id
    WHERE a.shop_id=p_shop_id AND o.status='active' AND o.revoked_at IS NULL
    ORDER BY o.display_name,l.name LIMIT 50) x),'[]'::jsonb) ELSE '[]'::jsonb END
 );
END;
$function$;
REVOKE ALL ON FUNCTION public.whatsapp_branch_purchase_request_snapshot(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_branch_purchase_request_snapshot(uuid,text) TO service_role;