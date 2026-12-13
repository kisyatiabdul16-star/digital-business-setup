-- WhatsApp-first inventory data model and merchant RPCs.
BEGIN;
CREATE TABLE IF NOT EXISTS private.inventory_locations (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 name text NOT NULL CHECK(char_length(btrim(name)) BETWEEN 2 AND 100),
 location_type text NOT NULL DEFAULT 'store' CHECK(location_type IN ('store','warehouse','transit')),
 fulfillment_enabled boolean NOT NULL DEFAULT true, priority integer NOT NULL DEFAULT 100,
 is_active boolean NOT NULL DEFAULT true, created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now(), UNIQUE(shop_id,name), UNIQUE(shop_id,id)
);
CREATE TABLE IF NOT EXISTS private.inventory_product_settings (
 shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
 tracking_enabled boolean NOT NULL DEFAULT false, allow_backorder boolean NOT NULL DEFAULT false,
 low_stock_threshold integer NOT NULL DEFAULT 5 CHECK(low_stock_threshold>=0),
 updated_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY(shop_id,product_id)
);
CREATE TABLE IF NOT EXISTS private.inventory_balances (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 location_id uuid NOT NULL, product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
 on_hand bigint NOT NULL DEFAULT 0 CHECK(on_hand>=0),
 reserved bigint NOT NULL DEFAULT 0 CHECK(reserved>=0 AND reserved<=on_hand),
 blocked bigint NOT NULL DEFAULT 0 CHECK(blocked>=0 AND blocked<=on_hand-reserved),
 available bigint GENERATED ALWAYS AS(on_hand-reserved-blocked) STORED,
 updated_at timestamptz NOT NULL DEFAULT now(),
 FOREIGN KEY(shop_id,location_id) REFERENCES private.inventory_locations(shop_id,id) ON DELETE RESTRICT,
 UNIQUE(location_id,product_id), UNIQUE(shop_id,id)
);
CREATE INDEX IF NOT EXISTS inventory_balances_shop_product_idx ON private.inventory_balances(shop_id,product_id);
CREATE INDEX IF NOT EXISTS inventory_balances_available_idx ON private.inventory_balances(shop_id,available);
CREATE TABLE IF NOT EXISTS private.inventory_movements (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 location_id uuid NOT NULL, product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
 movement_type text NOT NULL CHECK(movement_type IN('opening','receive','adjustment_in','adjustment_out','reserve','release','sale_commit','transfer_in','transfer_out','block','unblock')),
 quantity bigint NOT NULL CHECK(quantity>0), delta_on_hand bigint NOT NULL DEFAULT 0,
 delta_reserved bigint NOT NULL DEFAULT 0, delta_blocked bigint NOT NULL DEFAULT 0,
 reference_type text, reference_id uuid, request_id uuid NOT NULL UNIQUE,
 actor_user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
 note text CHECK(note IS NULL OR char_length(note)<=500), created_at timestamptz NOT NULL DEFAULT now(),
 FOREIGN KEY(shop_id,location_id) REFERENCES private.inventory_locations(shop_id,id) ON DELETE RESTRICT
);
CREATE INDEX IF NOT EXISTS inventory_movements_shop_product_created_idx ON private.inventory_movements(shop_id,product_id,created_at DESC);
CREATE INDEX IF NOT EXISTS inventory_movements_reference_idx ON private.inventory_movements(reference_type,reference_id);
ALTER TABLE private.inventory_locations ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.inventory_product_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.inventory_balances ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.inventory_movements ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.inventory_locations,private.inventory_product_settings,private.inventory_balances,private.inventory_movements FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION private.reject_inventory_movement_mutation()
RETURNS trigger LANGUAGE plpgsql SET search_path=''
AS $f$ BEGIN RAISE EXCEPTION 'Inventory movement ledger is append-only'; END; $f$;
DROP TRIGGER IF EXISTS inventory_movements_no_update_delete ON private.inventory_movements;
CREATE TRIGGER inventory_movements_no_update_delete BEFORE UPDATE OR DELETE ON private.inventory_movements
 FOR EACH ROW EXECUTE FUNCTION private.reject_inventory_movement_mutation();
DROP TRIGGER IF EXISTS inventory_movements_no_truncate ON private.inventory_movements;
CREATE TRIGGER inventory_movements_no_truncate BEFORE TRUNCATE ON private.inventory_movements
 FOR EACH STATEMENT EXECUTE FUNCTION private.reject_inventory_movement_mutation();

CREATE OR REPLACE FUNCTION private.ensure_inventory_default_location()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$ BEGIN
 INSERT INTO private.inventory_locations(shop_id,name,location_type,fulfillment_enabled,priority)
 VALUES(NEW.id,'Main Store','store',true,100) ON CONFLICT(shop_id,name) DO NOTHING;
 RETURN NEW;
END; $f$;
DROP TRIGGER IF EXISTS shops_create_inventory_location ON public.shops;
CREATE TRIGGER shops_create_inventory_location AFTER INSERT ON public.shops
 FOR EACH ROW EXECUTE FUNCTION private.ensure_inventory_default_location();
INSERT INTO private.inventory_locations(shop_id,name,location_type,fulfillment_enabled,priority)
SELECT id,'Main Store','store',true,100 FROM public.shops ON CONFLICT(shop_id,name) DO NOTHING;

CREATE OR REPLACE FUNCTION public.whatsapp_inventory_set_stock(p_sender_hash text,p_product_name text,p_quantity bigint,p_request_id uuid,p_note text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_shop uuid; v_user uuid; v_role text; v_pid uuid; v_name text; v_matches integer;
 v_location uuid; v_old bigint:=0; v_reserved bigint:=0; v_blocked bigint:=0; v_delta bigint; v_kind text;
BEGIN
 IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' OR p_product_name IS NULL
 OR char_length(btrim(p_product_name)) NOT BETWEEN 1 AND 150 OR p_quantity IS NULL OR p_quantity<0
 OR p_quantity>1000000000 OR p_request_id IS NULL OR (p_note IS NOT NULL AND char_length(p_note)>500)
 THEN RAISE EXCEPTION 'Invalid stock request'; END IF;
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
 SELECT on_hand,reserved,blocked INTO v_old,v_reserved,v_blocked FROM private.inventory_balances
 WHERE location_id=v_location AND product_id=v_pid FOR UPDATE;
 IF p_quantity<v_reserved+v_blocked THEN RAISE EXCEPTION 'Stock cannot be set below reserved and blocked quantity'; END IF;
 v_delta:=p_quantity-v_old;
 IF v_delta=0 THEN RETURN jsonb_build_object('success',true,'product_id',v_pid,'product_name',v_name,'on_hand',p_quantity,'reserved',v_reserved,'available',p_quantity-v_reserved-v_blocked,'unchanged',true); END IF;
 UPDATE private.inventory_balances SET on_hand=p_quantity,updated_at=now() WHERE location_id=v_location AND product_id=v_pid;
 v_kind:=CASE WHEN v_old=0 AND v_delta>0 THEN 'opening' WHEN v_delta>0 THEN 'receive' ELSE 'adjustment_out' END;
 INSERT INTO private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,request_id,actor_user_id,note)
 VALUES(v_shop,v_location,v_pid,v_kind,abs(v_delta),v_delta,p_request_id,v_user,p_note);
 RETURN jsonb_build_object('success',true,'product_id',v_pid,'product_name',v_name,'on_hand',p_quantity,'reserved',v_reserved,'available',p_quantity-v_reserved-v_blocked);
END; $f$;

CREATE OR REPLACE FUNCTION public.whatsapp_inventory_adjust_stock(p_sender_hash text,p_product_name text,p_delta bigint,p_request_id uuid,p_note text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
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
 ON CONFLICT(shop_id,product_id) DO NOTHING;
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

CREATE OR REPLACE FUNCTION public.whatsapp_inventory_summary(p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_shop uuid; v_role text; v_result jsonb;
BEGIN
 SELECT shop_id,operator_role INTO v_shop,v_role FROM public.whatsapp_manager_context(p_sender_hash);
 IF NOT FOUND OR v_role NOT IN('owner','manager','staff') THEN RAISE EXCEPTION 'Permission denied'; END IF;
 SELECT jsonb_build_object('tracked_products',count(DISTINCT s.product_id),'on_hand',coalesce(sum(b.on_hand),0),
 'reserved',coalesce(sum(b.reserved),0),'available',coalesce(sum(b.available),0))
 INTO v_result FROM private.inventory_product_settings s LEFT JOIN private.inventory_balances b
 ON b.shop_id=s.shop_id AND b.product_id=s.product_id WHERE s.shop_id=v_shop AND s.tracking_enabled;
 RETURN coalesce(v_result,'{}'::jsonb);
END; $f$;

CREATE OR REPLACE FUNCTION public.whatsapp_inventory_products(p_sender_hash text)
RETURNS TABLE(product_name text,on_hand bigint,reserved bigint,available bigint,low_stock boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_shop uuid; v_role text;
BEGIN
 SELECT shop_id,operator_role INTO v_shop,v_role FROM public.whatsapp_manager_context(p_sender_hash);
 IF NOT FOUND OR v_role NOT IN('owner','manager','staff') THEN RAISE EXCEPTION 'Permission denied'; END IF;
 RETURN QUERY SELECT p.name,coalesce(sum(b.on_hand),0)::bigint,coalesce(sum(b.reserved),0)::bigint,
 coalesce(sum(b.available),0)::bigint,coalesce(sum(b.available),0)<=s.low_stock_threshold
 FROM private.inventory_product_settings s JOIN public.products p ON p.id=s.product_id AND p.shop_id=s.shop_id
 LEFT JOIN private.inventory_balances b ON b.shop_id=s.shop_id AND b.product_id=s.product_id
 WHERE s.shop_id=v_shop AND s.tracking_enabled GROUP BY p.id,p.name,s.low_stock_threshold ORDER BY p.name LIMIT 30;
END; $f$;

REVOKE ALL ON FUNCTION public.whatsapp_inventory_set_stock(text,text,bigint,uuid,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_inventory_adjust_stock(text,text,bigint,uuid,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_inventory_summary(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_inventory_products(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_set_stock(text,text,bigint,uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_adjust_stock(text,text,bigint,uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_summary(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_products(text) TO service_role;
COMMIT;