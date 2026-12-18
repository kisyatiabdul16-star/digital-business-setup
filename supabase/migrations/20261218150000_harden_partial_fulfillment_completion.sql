-- Hardening for partial fulfillment: reject NULL/duplicate item payloads and
-- release (rather than commit) any undispatched remainder when a partially
-- fulfilled order is completed. Legacy orders without fulfillment events keep
-- the original completion behavior.

DO $patch$
DECLARE
  v_def text;
  v_new text;
BEGIN
  SELECT pg_get_functiondef('public.seller_record_order_fulfillment_dispatch(uuid,uuid,jsonb,text)'::regprocedure) INTO v_def;
  v_new := replace(v_def,
    'IF p_order_id IS NULL OR p_request_id IS NULL OR jsonb_typeof(p_items)<>''array'' OR jsonb_array_length(p_items)=0 THEN',
    'IF p_order_id IS NULL OR p_request_id IS NULL OR p_items IS NULL OR jsonb_typeof(p_items)<>''array'' OR jsonb_array_length(p_items)=0 THEN');
  IF v_new = v_def THEN RAISE EXCEPTION 'Dispatch validation patch did not match'; END IF;
  v_def := v_new;
  v_new := replace(v_def,
    'IF EXISTS(SELECT 1 FROM private.order_fulfillment_item_events e WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id AND e.request_id=p_request_id) THEN',
    'IF (SELECT count(*) FROM jsonb_array_elements(p_items)) <> (SELECT count(DISTINCT value->>''order_item_id'') FROM jsonb_array_elements(p_items)) THEN RAISE EXCEPTION ''Duplicate order_item_id in one dispatch request''; END IF;
 IF EXISTS(SELECT 1 FROM private.order_fulfillment_item_events e WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id AND e.request_id=p_request_id) THEN');
  IF v_new = v_def THEN RAISE EXCEPTION 'Duplicate-item validation patch did not match'; END IF;
  EXECUTE v_new;
END
$patch$;

DO $patch$
DECLARE
  v_def text;
  v_new text;
BEGIN
  SELECT pg_get_functiondef('private.finalize_order_inventory_reservation()'::regprocedure) INTO v_def;
  v_new := replace(v_def,
    'if new.status=''cancelled'' then
      v_kind:=''release''; v_on_hand_delta:=0;
    else
      v_kind:=''sale_commit''; v_on_hand_delta:=-v_item.outstanding_reserved;
    end if;',
    'if new.status=''cancelled'' OR exists (
      select 1 from private.order_fulfillment_item_events e
      where e.shop_id=new.shop_id and e.order_id=new.id
    ) then
      v_kind:=''release''; v_on_hand_delta:=0;
    else
      v_kind:=''sale_commit''; v_on_hand_delta:=-v_item.outstanding_reserved;
    end if;');
  IF v_new = v_def THEN RAISE EXCEPTION 'Completion trigger patch did not match'; END IF;
  v_new := replace(v_new,
    'case when new.status=''cancelled''
        then ''Outstanding order reservation released after cancellation''
        else ''Outstanding order reservation committed after completion''
      end,',
    'case when new.status=''cancelled''
        then ''Outstanding order reservation released after cancellation''
        when exists (select 1 from private.order_fulfillment_item_events e where e.shop_id=new.shop_id and e.order_id=new.id)
        then ''Undispatched remainder released after partial fulfillment completion''
        else ''Outstanding order reservation committed after completion''
      end,');
  EXECUTE v_new;
END
$patch$;
