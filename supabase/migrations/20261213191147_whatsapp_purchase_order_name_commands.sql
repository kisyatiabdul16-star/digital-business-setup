CREATE OR REPLACE FUNCTION public.whatsapp_create_purchase_order_by_name(
 p_shop_id uuid,p_supplier_name text,p_product_name text,p_quantity bigint,p_unit_cost numeric,p_currency text DEFAULT 'TZS',p_created_by uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE v_supplier uuid; v_product uuid;
BEGIN
 SELECT id INTO v_supplier FROM private.whatsapp_suppliers
 WHERE shop_id=p_shop_id AND is_active AND lower(supplier_name)=lower(btrim(p_supplier_name))
 ORDER BY created_at LIMIT 1;
 IF v_supplier IS NULL THEN RAISE EXCEPTION 'Supplier not found'; END IF;
 SELECT id INTO v_product FROM public.products
 WHERE shop_id=p_shop_id AND is_available AND lower(name)=lower(btrim(p_product_name))
 ORDER BY created_at DESC LIMIT 1;
 IF v_product IS NULL THEN RAISE EXCEPTION 'Product not found'; END IF;
 RETURN public.whatsapp_create_purchase_order(p_shop_id,v_supplier,v_product,p_quantity,p_unit_cost,p_currency,p_created_by);
END; $$;
CREATE OR REPLACE FUNCTION public.whatsapp_purchase_order_snapshot(p_shop_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT jsonb_build_object(
  'supplier_count',(SELECT count(*) FROM private.whatsapp_suppliers WHERE shop_id=p_shop_id AND is_active),
  'suppliers',COALESCE((SELECT jsonb_agg(jsonb_build_object('name',supplier_name,'phone',contact_phone) ORDER BY supplier_name)
   FROM private.whatsapp_suppliers WHERE shop_id=p_shop_id AND is_active),'[]'::jsonb),
  'open_purchase_orders',(SELECT count(*) FROM private.whatsapp_purchase_orders WHERE shop_id=p_shop_id AND status IN ('draft','submitted','partially_received')),
  'orders',COALESCE((SELECT jsonb_agg(jsonb_build_object('reference',po.order_reference,'supplier',s.supplier_name,'status',po.status,
    'product',i.product_name_snapshot,'quantity_ordered',i.quantity_ordered,'quantity_received',i.quantity_received,
    'unit_cost',i.unit_cost,'currency',po.currency,'created_at',po.created_at)
    ORDER BY po.created_at DESC) FROM private.whatsapp_purchase_orders po
    JOIN private.whatsapp_suppliers s ON s.id=po.supplier_id AND s.shop_id=po.shop_id
    JOIN private.whatsapp_purchase_order_items i ON i.purchase_order_id=po.id AND i.shop_id=po.shop_id
    WHERE po.shop_id=p_shop_id AND po.status<>'cancelled'),'[]'::jsonb)
 );
$$;
REVOKE ALL ON FUNCTION public.whatsapp_create_purchase_order_by_name(uuid,text,text,bigint,numeric,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_purchase_order_by_name(uuid,text,text,bigint,numeric,text,uuid) TO service_role;

