-- Reserve tracked product stock when order items are inserted, and settle/release on status change.
BEGIN;
CREATE OR REPLACE FUNCTION private.reserve_inventory_for_order_item()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_shop uuid; v_status text; v_tracking boolean; v_balance private.inventory_balances%ROWTYPE;
BEGIN
 IF NEW.product_id IS NULL THEN RETURN NEW; END IF;
 SELECT shop_id,status INTO v_shop,v_status FROM public.orders WHERE id=NEW.order_id;
 IF NOT FOUND OR v_status<>'pending' THEN RETURN NEW; END IF;
 SELECT tracking_enabled INTO v_tracking FROM private.inventory_product_settings
 WHERE shop_id=v_shop AND product_id=NEW.product_id;
 IF coalesce(v_tracking,false)=false THEN RETURN NEW; END IF;
 SELECT b.* INTO v_balance FROM private.inventory_balances b
 JOIN private.inventory_locations l ON l.id=b.location_id AND l.shop_id=b.shop_id
 WHERE b.shop_id=v_shop AND b.product_id=NEW.product_id AND l.is_active
 ORDER BY l.priority,l.created_at LIMIT 1 FOR UPDATE OF b;
 IF NOT FOUND OR v_balance.available<NEW.quantity THEN
  RAISE EXCEPTION 'Insufficient inventory for product %',NEW.product_id;
 END IF;
 UPDATE private.inventory_balances SET reserved=reserved+NEW.quantity,updated_at=now() WHERE id=v_balance.id;
 INSERT INTO private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_reserved,
  reference_type,reference_id,request_id,note)
 VALUES(v_shop,v_balance.location_id,NEW.product_id,'reserve',NEW.quantity,NEW.quantity,'order',NEW.order_id,
  gen_random_uuid(),'Automatic reservation for order item');
 RETURN NEW;
END; $f$;
DROP TRIGGER IF EXISTS orders_reserve_tracked_inventory ON public.orders;
DROP TRIGGER IF EXISTS order_items_reserve_tracked_inventory ON public.order_items;
CREATE TRIGGER order_items_reserve_tracked_inventory AFTER INSERT ON public.order_items
 FOR EACH ROW EXECUTE FUNCTION private.reserve_inventory_for_order_item();

CREATE OR REPLACE FUNCTION private.finalize_order_inventory_reservation()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_item record; v_balance private.inventory_balances%ROWTYPE; v_kind text;
 v_on_hand_delta bigint; v_reserved_delta bigint;
BEGIN
 IF OLD.status IS NOT DISTINCT FROM NEW.status OR NEW.status NOT IN('cancelled','completed') THEN RETURN NEW; END IF;
 FOR v_item IN SELECT oi.product_id,sum(oi.quantity)::bigint quantity
 FROM public.order_items oi JOIN private.inventory_product_settings ps
 ON ps.product_id=oi.product_id AND ps.shop_id=NEW.shop_id AND ps.tracking_enabled
 WHERE oi.order_id=NEW.id AND oi.product_id IS NOT NULL GROUP BY oi.product_id ORDER BY oi.product_id
 LOOP
  SELECT b.* INTO v_balance FROM private.inventory_balances b
  JOIN private.inventory_locations l ON l.id=b.location_id AND l.shop_id=b.shop_id
  WHERE b.shop_id=NEW.shop_id AND b.product_id=v_item.product_id AND l.is_active AND b.reserved>=v_item.quantity
  ORDER BY l.priority,l.created_at LIMIT 1 FOR UPDATE OF b;
  IF NOT FOUND THEN CONTINUE; END IF;
  IF NEW.status='cancelled' THEN
   v_kind:='release'; v_on_hand_delta:=0; v_reserved_delta:=-v_item.quantity;
   UPDATE private.inventory_balances SET reserved=reserved-v_item.quantity,updated_at=now() WHERE id=v_balance.id;
  ELSE
   v_kind:='sale_commit'; v_on_hand_delta:=-v_item.quantity; v_reserved_delta:=-v_item.quantity;
   UPDATE private.inventory_balances SET on_hand=on_hand-v_item.quantity,reserved=reserved-v_item.quantity,updated_at=now()
   WHERE id=v_balance.id;
  END IF;
  INSERT INTO private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,
   delta_reserved,reference_type,reference_id,request_id,note)
  VALUES(NEW.shop_id,v_balance.location_id,v_item.product_id,v_kind,v_item.quantity,v_on_hand_delta,v_reserved_delta,
   'order',NEW.id,gen_random_uuid(),CASE WHEN NEW.status='cancelled' THEN 'Reservation released after cancellation'
   ELSE 'Stock deducted after order completion' END);
 END LOOP;
 RETURN NEW;
END; $f$;
DROP TRIGGER IF EXISTS orders_finalize_inventory_reservation ON public.orders;
CREATE TRIGGER orders_finalize_inventory_reservation AFTER UPDATE OF status ON public.orders
 FOR EACH ROW EXECUTE FUNCTION private.finalize_order_inventory_reservation();
COMMIT;