CREATE TABLE IF NOT EXISTS private.whatsapp_suppliers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  supplier_name text NOT NULL CHECK (length(btrim(supplier_name)) BETWEEN 2 AND 120),
  contact_phone text,
  notes text,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (shop_id, id),
  CHECK (contact_phone IS NULL OR contact_phone ~ '^[0-9+(). -]{7,24}$'),
  CHECK (notes IS NULL OR length(notes) <= 500)
);
CREATE TABLE IF NOT EXISTS private.whatsapp_purchase_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  supplier_id uuid NOT NULL,
  order_reference text NOT NULL,
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','submitted','partially_received','received','cancelled')),
  currency text NOT NULL DEFAULT 'TZS' CHECK (currency ~ '^[A-Z]{3}$'),
  notes text,
  created_by uuid,
  submitted_at timestamptz,
  received_at timestamptz,
  cancelled_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (shop_id, order_reference),
  UNIQUE (shop_id, id),
  FOREIGN KEY (shop_id,supplier_id) REFERENCES private.whatsapp_suppliers(shop_id,id),
  CHECK (notes IS NULL OR length(notes) <= 500)
);
CREATE TABLE IF NOT EXISTS private.whatsapp_purchase_order_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL,
  purchase_order_id uuid NOT NULL,
  product_id uuid NOT NULL,
  product_name_snapshot text NOT NULL,
  quantity_ordered bigint NOT NULL CHECK (quantity_ordered > 0),
  quantity_received bigint NOT NULL DEFAULT 0 CHECK (quantity_received >= 0 AND quantity_received <= quantity_ordered),
  unit_cost numeric(18,2) NOT NULL CHECK (unit_cost >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (shop_id,purchase_order_id) REFERENCES private.whatsapp_purchase_orders(shop_id,id) ON DELETE CASCADE,
  FOREIGN KEY (product_id) REFERENCES public.products(id),
  CHECK (length(product_name_snapshot) BETWEEN 1 AND 200),
  UNIQUE (purchase_order_id,product_id)
);
CREATE INDEX IF NOT EXISTS whatsapp_suppliers_shop_active_idx ON private.whatsapp_suppliers(shop_id,is_active,supplier_name);
CREATE INDEX IF NOT EXISTS whatsapp_purchase_orders_shop_created_idx ON private.whatsapp_purchase_orders(shop_id,created_at DESC);
CREATE INDEX IF NOT EXISTS whatsapp_purchase_order_items_order_idx ON private.whatsapp_purchase_order_items(shop_id,purchase_order_id);
ALTER TABLE private.whatsapp_suppliers ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_purchase_orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_purchase_order_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.whatsapp_suppliers, private.whatsapp_purchase_orders, private.whatsapp_purchase_order_items FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.whatsapp_suppliers, private.whatsapp_purchase_orders, private.whatsapp_purchase_order_items TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_create_supplier(p_shop_id uuid,p_supplier_name text,p_contact_phone text DEFAULT NULL,p_notes text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE v_id uuid;
BEGIN
 IF p_shop_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.shops WHERE id=p_shop_id) THEN RAISE EXCEPTION 'Invalid shop'; END IF;
 IF p_supplier_name IS NULL OR length(btrim(p_supplier_name)) NOT BETWEEN 2 AND 120 THEN RAISE EXCEPTION 'Supplier name must be 2 to 120 characters'; END IF;
 IF p_contact_phone IS NOT NULL AND p_contact_phone !~ '^[0-9+(). -]{7,24}$' THEN RAISE EXCEPTION 'Invalid supplier phone'; END IF;
 IF p_notes IS NOT NULL AND length(p_notes)>500 THEN RAISE EXCEPTION 'Supplier notes too long'; END IF;
 INSERT INTO private.whatsapp_suppliers(shop_id,supplier_name,contact_phone,notes)
 VALUES(p_shop_id,btrim(p_supplier_name),NULLIF(btrim(p_contact_phone),''),NULLIF(btrim(p_notes),'')) RETURNING id INTO v_id;
 RETURN jsonb_build_object('supplier_id',v_id,'supplier_name',btrim(p_supplier_name),'created',true);
END; $$;
CREATE OR REPLACE FUNCTION public.whatsapp_create_purchase_order(
 p_shop_id uuid,p_supplier_id uuid,p_product_id uuid,p_quantity bigint,p_unit_cost numeric,p_currency text DEFAULT 'TZS',p_created_by uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE v_ref text; v_po uuid; v_product_name text;
BEGIN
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
 RETURN jsonb_build_object('purchase_order_id',v_po,'order_reference',v_ref,'product_name',v_product_name,'quantity',p_quantity,'unit_cost',p_unit_cost,'total_cost',p_quantity*p_unit_cost,'currency',p_currency,'status','draft');
END; $$;
CREATE OR REPLACE FUNCTION public.whatsapp_purchase_order_snapshot(p_shop_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT jsonb_build_object(
  'supplier_count',(SELECT count(*) FROM private.whatsapp_suppliers WHERE shop_id=p_shop_id AND is_active),
  'suppliers',COALESCE((SELECT jsonb_agg(jsonb_build_object('name',supplier_name,'phone',contact_phone) ORDER BY supplier_name) FROM private.whatsapp_suppliers WHERE shop_id=p_shop_id AND is_active),'[]'::jsonb),
  'open_purchase_orders',(SELECT count(*) FROM private.whatsapp_purchase_orders WHERE shop_id=p_shop_id AND status IN ('draft','submitted','partially_received')),
  'orders',COALESCE((SELECT jsonb_agg(jsonb_build_object('reference',po.order_reference,'supplier',s.supplier_name,'status',po.status,'product',i.product_name_snapshot,'quantity_ordered',i.quantity_ordered,'quantity_received',i.quantity_received,'unit_cost',i.unit_cost,'currency',po.currency,'created_at',po.created_at) ORDER BY po.created_at DESC)
   FROM private.whatsapp_purchase_orders po JOIN private.whatsapp_suppliers s ON s.id=po.supplier_id AND s.shop_id=po.shop_id
   JOIN private.whatsapp_purchase_order_items i ON i.purchase_order_id=po.id AND i.shop_id=po.shop_id
   WHERE po.shop_id=p_shop_id AND po.status<>'cancelled'),'[]'::jsonb)
 );
$$;
REVOKE ALL ON FUNCTION public.whatsapp_create_supplier(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_create_purchase_order(uuid,uuid,uuid,bigint,numeric,text,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_purchase_order_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_supplier(uuid,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_purchase_order(uuid,uuid,uuid,bigint,numeric,text,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_purchase_order_snapshot(uuid) TO service_role;