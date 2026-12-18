CREATE OR REPLACE FUNCTION private.capture_inventory_sale_cost_allocations()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_order public.orders%ROWTYPE;
  v_item public.order_items%ROWTYPE;
  v_movement record;
  v_position record;
  v_total_movement_qty bigint;
  v_covered bigint;
  v_remaining bigint;
  v_take bigint;
  v_unit_cost numeric(24,12);
  v_total_cost numeric(24,6);
  v_allocated_qty bigint;
  v_allocated_cost numeric(24,6);
  v_cost_currency text;
  v_cost_currency_count integer;
  v_has_unvalued boolean;
BEGIN
  IF NEW.movement_type<>'sale_commit' OR NEW.reference_type<>'order'
     OR NEW.reference_id IS NULL OR NEW.order_item_id IS NULL THEN RETURN NEW; END IF;
  SELECT * INTO v_order FROM public.orders WHERE id=NEW.reference_id AND shop_id=NEW.shop_id;
  IF NOT FOUND OR v_order.status<>'completed' THEN RETURN NEW; END IF;
  SELECT * INTO v_item FROM public.order_items WHERE id=NEW.order_item_id AND order_id=v_order.id;
  IF NOT FOUND OR v_item.product_id IS DISTINCT FROM NEW.product_id
     OR v_item.variant_id IS DISTINCT FROM NEW.variant_id
     OR v_item.unit_cost_snapshot IS NOT NULL THEN RETURN NEW; END IF;
  IF EXISTS (SELECT 1 FROM private.inventory_cost_source_sale_allocations a
             WHERE a.shop_id=NEW.shop_id AND a.order_item_id=v_item.id) THEN RETURN NEW; END IF;

  SELECT coalesce(sum(m.quantity),0)::bigint INTO v_total_movement_qty
  FROM private.inventory_movements m
  WHERE m.shop_id=NEW.shop_id AND m.reference_type='order'
    AND m.reference_id=v_order.id AND m.order_item_id=v_item.id
    AND m.movement_type='sale_commit';
  IF v_total_movement_qty<>v_item.quantity THEN RETURN NEW; END IF;

  FOR v_movement IN
    SELECT m.id,m.shop_id,m.location_id,m.product_id,m.variant_id,m.quantity
    FROM private.inventory_movements m
    WHERE m.shop_id=NEW.shop_id AND m.reference_type='order'
      AND m.reference_id=v_order.id AND m.order_item_id=v_item.id
      AND m.movement_type='sale_commit'
    ORDER BY m.location_id,m.product_id,m.variant_id NULLS FIRST,m.id
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(
      v_movement.shop_id::text||':'||v_movement.location_id::text||':'||
      v_movement.product_id::text||':'||coalesce(v_movement.variant_id::text,''),0
    ));

    SELECT min(p.currency),count(DISTINCT p.currency),
           coalesce(bool_or(p.position_status<>'valued'
             OR p.valuation_status NOT IN ('confirmed','valued')),false)
    INTO v_cost_currency,v_cost_currency_count,v_has_unvalued
    FROM private.inventory_cost_source_layer_positions p
    WHERE p.shop_id=v_movement.shop_id AND p.location_id=v_movement.location_id
      AND p.product_id=v_movement.product_id
      AND p.variant_id IS NOT DISTINCT FROM v_movement.variant_id
      AND p.good_units_remaining>0;
    IF coalesce(v_cost_currency_count,0)<>1
       OR v_cost_currency IS DISTINCT FROM v_order.currency
       OR v_has_unvalued THEN RETURN NEW; END IF;

    SELECT coalesce(sum(p.good_units_remaining),0)::bigint INTO v_covered
    FROM private.inventory_cost_source_layer_positions p
    WHERE p.shop_id=v_movement.shop_id AND p.location_id=v_movement.location_id
      AND p.product_id=v_movement.product_id
      AND p.variant_id IS NOT DISTINCT FROM v_movement.variant_id
      AND p.currency=v_order.currency AND p.position_status='valued'
      AND p.valuation_status IN ('confirmed','valued') AND p.good_units_remaining>0;
    IF v_covered<v_movement.quantity THEN RETURN NEW; END IF;
  END LOOP;

  FOR v_movement IN
    SELECT m.id,m.shop_id,m.location_id,m.product_id,m.variant_id,m.quantity
    FROM private.inventory_movements m
    WHERE m.shop_id=NEW.shop_id AND m.reference_type='order'
      AND m.reference_id=v_order.id AND m.order_item_id=v_item.id
      AND m.movement_type='sale_commit'
    ORDER BY m.location_id,m.product_id,m.variant_id NULLS FIRST,m.id
  LOOP
    v_remaining:=v_movement.quantity;
    FOR v_position IN
      SELECT p.cost_source_layer_id,p.good_units_remaining,p.good_cost_remaining,
             p.currency,s.created_at
      FROM private.inventory_cost_source_layer_positions p
      JOIN private.inventory_cost_source_layers s ON s.id=p.cost_source_layer_id
      WHERE p.shop_id=v_movement.shop_id AND p.location_id=v_movement.location_id
        AND p.product_id=v_movement.product_id
        AND p.variant_id IS NOT DISTINCT FROM v_movement.variant_id
        AND p.currency=v_order.currency AND p.position_status='valued'
        AND p.valuation_status IN ('confirmed','valued') AND p.good_units_remaining>0
      ORDER BY s.created_at,s.id
    LOOP
      EXIT WHEN v_remaining<=0;
      v_take:=least(v_remaining,v_position.good_units_remaining);
      IF v_take=v_position.good_units_remaining THEN
        v_total_cost:=v_position.good_cost_remaining;
      ELSE
        v_total_cost:=round(v_position.good_cost_remaining*v_take::numeric/v_position.good_units_remaining,6);
      END IF;
      v_unit_cost:=round(v_total_cost/v_take,12);
      INSERT INTO private.inventory_cost_source_sale_allocations(
        shop_id,inventory_movement_id,order_id,order_item_id,cost_source_layer_id,
        location_id,product_id,variant_id,quantity_allocated,unit_cost,total_cost,currency,request_id
      ) VALUES (
        v_movement.shop_id,v_movement.id,v_order.id,v_item.id,v_position.cost_source_layer_id,
        v_movement.location_id,v_movement.product_id,v_movement.variant_id,
        v_take,v_unit_cost,v_total_cost,v_order.currency,gen_random_uuid()
      );
      v_remaining:=v_remaining-v_take;
    END LOOP;
    IF v_remaining<>0 THEN RAISE EXCEPTION 'Sale cost allocation changed during commit; transaction must retry'; END IF;
  END LOOP;

  SELECT coalesce(sum(a.quantity_allocated),0)::bigint,
         coalesce(sum(a.total_cost),0)::numeric(24,6)
  INTO v_allocated_qty,v_allocated_cost
  FROM private.inventory_cost_source_sale_allocations a
  WHERE a.shop_id=NEW.shop_id AND a.order_item_id=v_item.id;
  IF v_allocated_qty=v_item.quantity THEN
    UPDATE public.order_items
    SET unit_cost_snapshot=round(v_allocated_cost/v_item.quantity,12),
        total_cost_snapshot=v_allocated_cost,
        cost_currency_snapshot=v_order.currency,
        cost_valuation_status='valued'
    WHERE id=v_item.id AND unit_cost_snapshot IS NULL;
  END IF;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION private.post_order_item_cogs_journal()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_order public.orders%ROWTYPE;
  v_allocated_qty bigint;
  v_allocated_cost numeric(24,6);
  v_movement_qty bigint;
  v_cogs_account uuid;
  v_inventory_account uuid;
  v_entry_id uuid;
  v_existing_id uuid;
  v_entry_ref text;
BEGIN
  IF NEW.unit_cost_snapshot IS NULL
     OR OLD.unit_cost_snapshot IS NOT NULL
     OR NEW.total_cost_snapshot IS NULL
     OR NEW.cost_currency_snapshot IS NULL THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    NEW.order_id::text||':sale-cogs:'||NEW.id::text,0
  ));

  SELECT * INTO v_order FROM public.orders WHERE id=NEW.order_id FOR UPDATE;
  IF NOT FOUND OR v_order.status<>'completed'
     OR v_order.currency IS DISTINCT FROM NEW.cost_currency_snapshot THEN
    RETURN NEW;
  END IF;

  SELECT coalesce(sum(a.quantity_allocated),0)::bigint,
         coalesce(sum(a.total_cost),0)::numeric(24,6)
  INTO v_allocated_qty,v_allocated_cost
  FROM private.inventory_cost_source_sale_allocations a
  WHERE a.shop_id=v_order.shop_id AND a.order_id=v_order.id
    AND a.order_item_id=NEW.id;

  SELECT coalesce(sum(m.quantity),0)::bigint INTO v_movement_qty
  FROM private.inventory_movements m
  WHERE m.shop_id=v_order.shop_id AND m.reference_type='order'
    AND m.reference_id=v_order.id AND m.order_item_id=NEW.id
    AND m.movement_type='sale_commit';

  IF v_allocated_qty<>NEW.quantity
     OR v_movement_qty<>NEW.quantity
     OR round(v_allocated_cost,6)<>round(NEW.total_cost_snapshot,6)
     OR EXISTS (
       SELECT 1
       FROM private.inventory_movements m
       WHERE m.shop_id=v_order.shop_id AND m.reference_type='order'
         AND m.reference_id=v_order.id AND m.order_item_id=NEW.id
         AND m.movement_type='sale_commit'
         AND coalesce((
           SELECT sum(a.quantity_allocated)
           FROM private.inventory_cost_source_sale_allocations a
           WHERE a.inventory_movement_id=m.id
         ),0)<>m.quantity
     ) THEN
    RETURN NEW;
  END IF;

  SELECT id INTO v_existing_id
  FROM private.finance_journal_entries
  WHERE shop_id=v_order.shop_id AND source_type='sale_cogs' AND source_id=NEW.id;
  IF v_existing_id IS NOT NULL THEN RETURN NEW; END IF;

  IF NEW.total_cost_snapshot<=0 THEN RETURN NEW; END IF;

  INSERT INTO private.finance_accounts(
    shop_id,account_code,account_name,account_type,currency,is_system
  ) VALUES (
    v_order.shop_id,'COGS-'||v_order.currency,'Cost of goods sold','expense',v_order.currency,true
  )
  ON CONFLICT(shop_id,account_code) DO UPDATE SET is_active=true
  RETURNING id INTO v_cogs_account;

  INSERT INTO private.finance_accounts(
    shop_id,account_code,account_name,account_type,currency,is_system
  ) VALUES (
    v_order.shop_id,'INVENTORY-'||v_order.currency,'Inventory asset','asset',v_order.currency,true
  )
  ON CONFLICT(shop_id,account_code) DO UPDATE SET is_active=true
  RETURNING id INTO v_inventory_account;

  v_entry_ref:='COGS-'||v_order.order_reference||'-'||left(replace(NEW.id::text,'-',''),12);

  INSERT INTO private.finance_journal_entries(
    shop_id,entry_reference,entry_date,currency,description,source_type,source_id,
    request_id,status,actor_user_id
  ) VALUES (
    v_order.shop_id,v_entry_ref,v_order.created_at::date,
    v_order.currency,'COGS for order '||v_order.order_reference||' item '||NEW.id,
    'sale_cogs',NEW.id,gen_random_uuid(),'draft',NULL
  ) RETURNING id INTO v_entry_id;

  INSERT INTO private.finance_journal_lines(
    journal_entry_id,shop_id,account_id,line_description,debit
  ) VALUES (
    v_entry_id,v_order.shop_id,v_cogs_account,
    'Cost of goods sold - '||v_order.order_reference,NEW.total_cost_snapshot
  );

  INSERT INTO private.finance_journal_lines(
    journal_entry_id,shop_id,account_id,line_description,credit
  ) VALUES (
    v_entry_id,v_order.shop_id,v_inventory_account,
    'Inventory asset released - '||v_order.order_reference,NEW.total_cost_snapshot
  );

  UPDATE private.finance_journal_entries
  SET status='posted',posted_at=now()
  WHERE id=v_entry_id AND status='draft';

  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_smart_reorder_snapshot(p_shop_id uuid, p_lookback_days integer DEFAULT 30, p_target_cover_days integer DEFAULT 14)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_result jsonb;
BEGIN
  IF p_shop_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.shops s WHERE s.id=p_shop_id) THEN RAISE EXCEPTION 'A valid shop is required'; END IF;
  IF p_lookback_days NOT BETWEEN 7 AND 90 OR p_target_cover_days NOT BETWEEN 3 AND 60 THEN RAISE EXCEPTION 'Forecast period or target coverage is outside allowed range'; END IF;
  WITH sold AS (
    SELECT oi.product_id,sum(oi.quantity)::bigint units_sold,count(DISTINCT o.id)::integer completed_orders
    FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id
    WHERE o.shop_id=p_shop_id AND o.created_at>=pg_catalog.now()-(p_lookback_days||' days')::interval
      AND o.status='completed' GROUP BY oi.product_id
  ), stock AS (
    SELECT b.product_id,sum(b.available)::bigint available
    FROM private.inventory_balances b WHERE b.shop_id=p_shop_id GROUP BY b.product_id
  ), incoming AS (
    SELECT poi.product_id,
      sum(greatest(0,poi.quantity_ordered-poi.quantity_received))::bigint incoming_units,
      count(distinct po.id)::integer open_purchase_orders
    FROM private.whatsapp_purchase_order_items poi
    JOIN private.whatsapp_purchase_orders po
      ON po.id=poi.purchase_order_id AND po.shop_id=poi.shop_id
    WHERE poi.shop_id=p_shop_id
      AND po.status IN ('submitted','partially_received')
      AND poi.quantity_ordered>poi.quantity_received
    GROUP BY poi.product_id
  ), forecast AS (
    SELECT p.id product_id,p.name product_name,COALESCE(st.available,0)::bigint available,
      COALESCE(inc.incoming_units,0)::bigint incoming_units,
      COALESCE(inc.open_purchase_orders,0)::integer open_purchase_orders,
      COALESCE(ps.low_stock_threshold,0)::integer low_stock_threshold,
      COALESCE(s.units_sold,0)::bigint units_sold_in_period,COALESCE(s.completed_orders,0)::integer completed_orders_in_period,
      (COALESCE(s.units_sold,0)::numeric/p_lookback_days)::numeric average_daily_units,
      CASE WHEN COALESCE(s.units_sold,0)>0 THEN COALESCE(st.available,0)::numeric/(COALESCE(s.units_sold,0)::numeric/p_lookback_days) END estimated_days_of_cover,
      CASE WHEN COALESCE(s.units_sold,0)>0 THEN greatest(0::numeric,
        ceil((COALESCE(s.units_sold,0)::numeric/p_lookback_days)*p_target_cover_days)
        -COALESCE(st.available,0)-COALESCE(inc.incoming_units,0))::bigint END suggested_reorder_units
    FROM public.products p JOIN private.inventory_product_settings ps
      ON ps.shop_id=p.shop_id AND ps.product_id=p.id AND ps.tracking_enabled=true
    LEFT JOIN stock st ON st.product_id=p.id LEFT JOIN sold s ON s.product_id=p.id
    LEFT JOIN incoming inc ON inc.product_id=p.id
    WHERE p.shop_id=p_shop_id AND p.is_available=true
  ), ranked AS (
    SELECT *,CASE WHEN units_sold_in_period=0 THEN 'insufficient_sales_history'
      WHEN available+incoming_units<=low_stock_threshold AND suggested_reorder_units>0 THEN 'reorder_now'
      WHEN suggested_reorder_units>0 THEN 'reorder_soon' ELSE 'stock_healthy' END recommendation
    FROM forecast
  )
  SELECT pg_catalog.jsonb_build_object(
    'generated_at',pg_catalog.now(),'shop_id',p_shop_id,'lookback_days',p_lookback_days,'target_cover_days',p_target_cover_days,
    'tracked_product_count',count(*),'reorder_now_count',count(*) FILTER(WHERE recommendation='reorder_now'),
    'reorder_soon_count',count(*) FILTER(WHERE recommendation='reorder_soon'),
    'products_without_sales_history',count(*) FILTER(WHERE recommendation='insufficient_sales_history'),
    'open_incoming_units',COALESCE(sum(incoming_units),0),
    'recommendations',COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'product_id',product_id,'product_name',product_name,'available',available,
      'incoming_units',incoming_units,'open_purchase_orders',open_purchase_orders,
      'net_available_after_incoming',available+incoming_units,'low_stock_threshold',low_stock_threshold,
      'units_sold_in_period',units_sold_in_period,'completed_orders_in_period',completed_orders_in_period,
      'average_daily_units',pg_catalog.round(average_daily_units,2),
      'estimated_days_of_cover',CASE WHEN estimated_days_of_cover IS NULL THEN NULL ELSE pg_catalog.round(estimated_days_of_cover,1) END,
      'suggested_reorder_units',suggested_reorder_units,'recommendation',recommendation
    ) ORDER BY CASE recommendation WHEN 'reorder_now' THEN 1 WHEN 'reorder_soon' THEN 2 WHEN 'insufficient_sales_history' THEN 3 ELSE 4 END,
      estimated_days_of_cover NULLS LAST,product_name),'[]'::jsonb),
    'policy','read_only_forecast_based_on_completed_order_units_and_available_stock_plus_submitted_purchase_order_incoming; no purchase orders or stock changes'
  ) INTO v_result FROM ranked;
  RETURN v_result;
END; $function$;

CREATE OR REPLACE FUNCTION public.whatsapp_loyalty_customer_statement(p_shop_id uuid, p_customer_phone text, p_customer_phone_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_phone text;
 v_earned integer := 0;
 v_balances jsonb;
 v_history jsonb;
 v_enabled boolean := true;
BEGIN
 IF auth.role() IS NOT NULL AND auth.role() <> 'service_role' THEN
   RAISE EXCEPTION 'Service role required';
 END IF;
 v_phone := regexp_replace(COALESCE(p_customer_phone,''), '[^0-9]', '', 'g');
 IF p_shop_id IS NULL OR v_phone !~ '^[0-9]{8,15}$'
    OR p_customer_phone_hash !~ '^[0-9a-f]{64}$' THEN
   RAISE EXCEPTION 'Invalid loyalty customer identity';
 END IF;
 SELECT COALESCE(s.enabled,true) INTO v_enabled
 FROM (SELECT true) seed
 LEFT JOIN private.whatsapp_loyalty_settings s ON s.shop_id=p_shop_id;

 IF v_enabled THEN
   WITH eligible AS (
     SELECT o.id,o.currency,o.total_amount,
       floor(o.total_amount * COALESCE(cfg.points_per_currency_unit,0.001))::integer points
     FROM public.orders o
     LEFT JOIN private.whatsapp_loyalty_settings cfg ON cfg.shop_id=o.shop_id
     WHERE o.shop_id=p_shop_id
       AND regexp_replace(COALESCE(o.customer_phone,''),'[^0-9]','','g')=v_phone
       AND o.status='completed'
       AND o.total_amount >= COALESCE(cfg.minimum_order_amount,1000)
       AND floor(o.total_amount * COALESCE(cfg.points_per_currency_unit,0.001)) >= 1
   )
   INSERT INTO private.whatsapp_loyalty_ledger(shop_id,customer_phone_hash,order_id,entry_type,points,currency,note)
   SELECT p_shop_id,p_customer_phone_hash,e.id,'earn',e.points,e.currency,'Pointi za oda iliyokamilishwa'
   FROM eligible e
   ON CONFLICT (shop_id,order_id,entry_type) DO NOTHING;
 END IF;

 SELECT COALESCE(jsonb_agg(jsonb_build_object('currency',b.currency,'points',b.points) ORDER BY b.currency),'[]'::jsonb)
 INTO v_balances
 FROM (
   SELECT currency,sum(points)::integer points
   FROM private.whatsapp_loyalty_ledger
   WHERE shop_id=p_shop_id AND customer_phone_hash=p_customer_phone_hash
   GROUP BY currency HAVING sum(points)<>0
 ) b;

 SELECT COALESCE(jsonb_agg(jsonb_build_object(
   'entry_type',h.entry_type,'points',h.points,'currency',h.currency,'note',h.note,'created_at',h.created_at
 ) ORDER BY h.created_at DESC),'[]'::jsonb)
 INTO v_history
 FROM (
   SELECT entry_type,points,currency,note,created_at
   FROM private.whatsapp_loyalty_ledger
   WHERE shop_id=p_shop_id AND customer_phone_hash=p_customer_phone_hash
   ORDER BY created_at DESC LIMIT 10
 ) h;

 RETURN jsonb_build_object('enabled',v_enabled,'balances',v_balances,'history',v_history,
   'earn_rule','Pointi 1 kwa kila TSh 1,000 ya oda iliyokamilishwa; kiwango kinaweza kusanidiwa na duka.',
   'redemption_enabled',false);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_order_exception_queue(p_shop_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_result jsonb;
BEGIN
  IF p_shop_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.shops s WHERE s.id=p_shop_id) THEN
    RAISE EXCEPTION 'Shop not found';
  END IF;
  WITH order_exceptions AS (
    SELECT o.shop_id,o.id order_id,o.order_reference,o.status order_status,o.total_amount,o.currency,o.created_at,
      f.delivery_status,f.courier_name,f.updated_at delivery_updated_at,
      CASE
        WHEN f.delivery_status='failed' THEN 'delivery_failed'
        WHEN f.delivery_status='returned' THEN 'delivery_returned'
        WHEN o.status IN ('pending','confirmed') AND o.created_at < now()-interval '30 minutes' THEN 'stale_open_order'
        WHEN o.status='confirmed' AND o.delivery_location_received_at IS NULL
          AND o.created_at < now()-interval '15 minutes' THEN 'confirmed_order_missing_delivery_location'
        ELSE NULL
      END exception_type,
      CASE
        WHEN f.delivery_status='failed' THEN 'review_failure_then_reassign_registered_courier_with_confirmation'
        WHEN f.delivery_status='returned' THEN 'inspect_return_condition_before_any_stock_adjustment'
        WHEN o.status='confirmed' AND o.delivery_location_received_at IS NULL THEN 'restart_delivery_location_request_or_confirm_pickup'
        ELSE 'merchant_review_order_then_use_existing_confirm_or_cancel_flow'
      END recommended_action,
      COALESCE(f.updated_at,o.created_at) exception_since
    FROM public.orders o
    LEFT JOIN private.whatsapp_order_fulfillments f ON f.shop_id=o.shop_id AND f.order_id=o.id
    WHERE (p_shop_id IS NULL OR o.shop_id=p_shop_id)
      AND (f.delivery_status IN ('failed','returned')
        OR (o.status IN ('pending','confirmed') AND o.created_at < now()-interval '30 minutes')
        OR (o.status='confirmed' AND o.delivery_location_received_at IS NULL
          AND o.created_at < now()-interval '15 minutes'))
  ),
  expired_delivery_sessions AS (
    SELECT s.shop_id,s.order_id,o.order_reference,o.status order_status,
      'expired_delivery_location_session'::text exception_type,
      'restart_delivery_location_request_if_order_is_still_active'::text recommended_action,
      s.expires_at exception_since
    FROM private.whatsapp_order_delivery_sessions s
    JOIN public.orders o ON o.id=s.order_id AND o.shop_id=s.shop_id
    WHERE s.status='pending' AND s.expires_at<=now()
      AND (p_shop_id IS NULL OR s.shop_id=p_shop_id)
  ),
  combined AS (
    SELECT shop_id,order_id,order_reference,order_status,exception_type,recommended_action,exception_since
    FROM order_exceptions WHERE exception_type IS NOT NULL
    UNION ALL
    SELECT shop_id,order_id,order_reference,order_status,exception_type,recommended_action,exception_since
    FROM expired_delivery_sessions
  ),
  counts AS (SELECT exception_type,count(*)::integer total FROM combined GROUP BY exception_type)
  SELECT jsonb_build_object(
    'generated_at',now(),
    'scope',CASE WHEN p_shop_id IS NULL THEN 'all_shops' ELSE 'single_shop' END,
    'shop_id',p_shop_id,
    'exception_count',(SELECT count(*)::integer FROM combined),
    'exceptions_by_type',COALESCE((SELECT jsonb_object_agg(exception_type,total) FROM counts),'{}'::jsonb),
    'exceptions',COALESCE((
      SELECT jsonb_agg(to_jsonb(q)) FROM (
        SELECT c.shop_id,c.order_id,c.order_reference,c.order_status,c.exception_type,
          c.recommended_action,c.exception_since,o.total_amount,o.currency,
          f.delivery_status,f.courier_name,COALESCE(fe.recent_events,'[]'::jsonb) recent_fulfillment_events,
          ma.last_manager_action_at,ma.last_manager_action
        FROM combined c
        JOIN public.orders o ON o.id=c.order_id AND o.shop_id=c.shop_id
        LEFT JOIN private.whatsapp_order_fulfillments f ON f.shop_id=c.shop_id AND f.order_id=c.order_id
        LEFT JOIN LATERAL (
          SELECT jsonb_agg(jsonb_build_object('event_type',x.event_type,'old_status',x.old_status,
            'new_status',x.new_status,'created_at',x.created_at) ORDER BY x.created_at DESC) recent_events
          FROM (
            SELECT e.event_type,e.old_status,e.new_status,e.created_at
            FROM private.whatsapp_fulfillment_events e
            WHERE e.shop_id=c.shop_id AND e.order_id=c.order_id
            ORDER BY e.created_at DESC LIMIT 5
          ) x
        ) fe ON true
        LEFT JOIN LATERAL (
          SELECT a.created_at last_manager_action_at,a.action_type last_manager_action
          FROM private.whatsapp_command_audit a
          WHERE a.shop_id=c.shop_id AND a.target_id=c.order_id
          ORDER BY a.created_at DESC LIMIT 1
        ) ma ON true
        ORDER BY c.exception_since ASC,c.order_reference LIMIT 100
      ) q
    ),'[]'::jsonb),
    'automation_policy','read_only_no_order_inventory_or_delivery_state_changes',
    'recovery_policy','Use existing owner_manager_confirmed_flows; inspect stock and fulfillment evidence before corrections'
  ) INTO v_result;
  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_business_insights_snapshot(p_shop_id uuid DEFAULT NULL::uuid, p_period_days integer DEFAULT 7)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_result jsonb;
BEGIN
 IF p_period_days NOT BETWEEN 1 AND 90 THEN
  RAISE EXCEPTION 'Period must be between 1 and 90 days';
 END IF;
 IF p_shop_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.shops s WHERE s.id=p_shop_id) THEN
  RAISE EXCEPTION 'Shop not found';
 END IF;

 WITH scoped_orders AS (
  SELECT o.* FROM public.orders o
  WHERE (p_shop_id IS NULL OR o.shop_id=p_shop_id)
   AND o.created_at >= pg_catalog.now() - (p_period_days || ' days')::interval
 ), sales AS (
  SELECT shop_id,currency,
   count(*)::integer orders_total,
   count(*) FILTER (WHERE status='pending')::integer orders_pending,
   count(*) FILTER (WHERE status='confirmed')::integer orders_confirmed,
   count(*) FILTER (WHERE status='completed')::integer orders_completed,
   count(*) FILTER (WHERE status='cancelled')::integer orders_cancelled,
   COALESCE(sum(total_amount) FILTER (WHERE status='completed'),0) fulfilled_sales_value
  FROM scoped_orders GROUP BY shop_id,currency
 ), best_sellers AS (
  SELECT oi.product_id,oi.product_name_snapshot,
   sum(oi.quantity)::bigint units_sold,
   sum(oi.line_total)::numeric gross_order_value,
   count(DISTINCT o.id)::integer completed_orders
  FROM public.order_items oi
  JOIN scoped_orders o ON o.id=oi.order_id
  WHERE o.status='completed'
  GROUP BY oi.product_id,oi.product_name_snapshot
  ORDER BY units_sold DESC,gross_order_value DESC
  LIMIT 10
 ), stock AS (
  SELECT b.shop_id,b.product_id,p.name product_name,
   sum(b.on_hand)::bigint on_hand,
   sum(b.reserved)::bigint reserved,
   sum(b.blocked)::bigint blocked,
   sum(b.available)::bigint available,
   COALESCE(max(ps.low_stock_threshold),0)::integer low_stock_threshold,
   bool_or(COALESCE(ps.tracking_enabled,false)) tracking_enabled
  FROM private.inventory_balances b
  JOIN public.products p ON p.id=b.product_id AND p.shop_id=b.shop_id
  LEFT JOIN private.inventory_product_settings ps ON ps.shop_id=b.shop_id AND ps.product_id=b.product_id
  WHERE (p_shop_id IS NULL OR b.shop_id=p_shop_id)
  GROUP BY b.shop_id,b.product_id,p.name
 ), delayed_delivery AS (
  SELECT f.shop_id,f.order_id,o.order_reference,f.delivery_status,f.updated_at,
   CASE WHEN f.delivery_status IN ('preparing','ready_for_pickup') THEN 'preparation_over_60_minutes'
    ELSE 'delivery_over_120_minutes' END delay_reason
  FROM private.whatsapp_order_fulfillments f
  JOIN public.orders o ON o.id=f.order_id AND o.shop_id=f.shop_id
  WHERE (p_shop_id IS NULL OR f.shop_id=p_shop_id)
   AND ((f.delivery_status IN ('preparing','ready_for_pickup') AND f.updated_at < pg_catalog.now()-interval '60 minutes')
    OR (f.delivery_status IN ('assigned','picked_up','in_transit') AND f.updated_at < pg_catalog.now()-interval '120 minutes'))
 ), credit AS (
  SELECT a.shop_id,e.currency,
   COALESCE(sum(CASE WHEN e.entry_type='charge' THEN e.amount ELSE -e.amount END),0) outstanding
  FROM private.whatsapp_customer_credit_accounts a
  JOIN private.whatsapp_customer_credit_entries e ON e.account_id=a.id AND e.shop_id=a.shop_id
  WHERE (p_shop_id IS NULL OR a.shop_id=p_shop_id)
  GROUP BY a.shop_id,e.currency
 )
 SELECT pg_catalog.jsonb_build_object(
  'generated_at',pg_catalog.now(),
  'period_days',p_period_days,
  'scope',CASE WHEN p_shop_id IS NULL THEN 'all_shops' ELSE 'single_shop' END,
  'shop_id',p_shop_id,
  'sales_by_shop_currency',COALESCE((SELECT pg_catalog.jsonb_agg(to_jsonb(s)) FROM sales s),'[]'::jsonb),
  'top_products_by_completed_orders',COALESCE((SELECT pg_catalog.jsonb_agg(to_jsonb(t)) FROM best_sellers t),'[]'::jsonb),
  'low_stock_products',COALESCE((
   SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'shop_id',x.shop_id,'product_id',x.product_id,'product_name',x.product_name,
    'on_hand',x.on_hand,'reserved',x.reserved,'blocked',x.blocked,'available',x.available,
    'low_stock_threshold',x.low_stock_threshold
   ) ORDER BY x.available ASC,x.product_name)
   FROM stock x WHERE x.tracking_enabled AND x.available<=x.low_stock_threshold
  ),'[]'::jsonb),
  'low_stock_count',(SELECT count(*)::integer FROM stock x WHERE x.tracking_enabled AND x.available<=x.low_stock_threshold),
  'delayed_deliveries',COALESCE((
   SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'shop_id',d.shop_id,'order_id',d.order_id,'order_reference',d.order_reference,
    'delivery_status',d.delivery_status,'updated_at',d.updated_at,'delay_reason',d.delay_reason
   ) ORDER BY d.updated_at ASC)
   FROM (SELECT * FROM delayed_delivery ORDER BY updated_at ASC LIMIT 100) d
  ),'[]'::jsonb),
  'delayed_delivery_count',(SELECT count(*)::integer FROM delayed_delivery),
  'customer_credit_outstanding_by_shop_currency',COALESCE((SELECT pg_catalog.jsonb_agg(to_jsonb(c)) FROM credit c),'[]'::jsonb),
  'data_policy','aggregated_business_metrics_no_customer_phone_or_sender_hash',
  'revenue_policy','completed_order_value_not_customer_payment_or_cash_received',
  'automation_policy','read_only_recommendations_no_stock_order_or_delivery_mutations'
 ) INTO v_result;
 RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_business_report(p_sender_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_shop_id uuid;
 v_currency text;
 v_report jsonb;
begin
 if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$' then
  raise exception 'Invalid WhatsApp operator identity';
 end if;

 select s.id,s.currency into v_shop_id,v_currency
 from private.whatsapp_merchant_operators o
 join public.shops s on s.id=o.shop_id
 where o.sender_hash=p_sender_hash
   and o.status='active'
   and s.status='active'
   and o.operator_role in ('owner','manager')
 order by o.linked_at desc
 limit 1;

 if v_shop_id is null then
  raise exception 'Permission denied';
 end if;

 select jsonb_build_object(
  'currency',v_currency,
  'period_days',7,
  'orders_total',count(*),
  'orders_pending',count(*) filter(where o.status='pending'),
  'orders_confirmed',count(*) filter(where o.status='confirmed'),
  'orders_completed',count(*) filter(where o.status='completed'),
  'orders_cancelled',count(*) filter(where o.status='cancelled'),
  'fulfilled_sales_value',coalesce(sum(o.total_amount) filter(where o.status='completed'),0)
 ) into v_report
 from public.orders o
 where o.shop_id=v_shop_id
   and o.created_at >= now() - interval '7 days';

 return v_report || jsonb_build_object(
  'credit_outstanding',
  coalesce((
   select sum(case when e.entry_type='charge' then e.amount else -e.amount end)
   from private.whatsapp_customer_credit_accounts a
   join private.whatsapp_customer_credit_entries e on e.account_id=a.id
   where a.shop_id=v_shop_id
  ),0)
 );
end;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_orders(p_sender_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_shop_id uuid;
begin
  select c.shop_id into v_shop_id
  from public.whatsapp_manager_context(p_sender_hash) as c;
  if not found then
    raise exception 'WhatsApp operator not linked';
  end if;

  return coalesce((
    select pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'reference', q.order_reference,
        'status', q.status,
        'total', q.total_amount,
        'currency', q.currency,
        'created_at', q.created_at
      )
      order by q.created_at desc
    )
    from (
      select o.order_reference,o.status,o.total_amount,o.currency,o.created_at
      from public.orders o
      where o.shop_id=v_shop_id
      order by o.created_at desc
      limit 5
    ) q
  ), '[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION public.platform_admin_overview_snapshot()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'shops_total', (SELECT count(*) FROM public.shops),
    'shops_active', (SELECT count(*) FROM public.shops WHERE status = 'active'),
    'products_total', (SELECT count(*) FROM public.products),
    'orders_total', (SELECT count(*) FROM public.orders),
    'orders_last_30_days', (
      SELECT count(*) FROM public.orders WHERE created_at >= now() - interval '30 days'
    ),
    'registered_accounts', (
      SELECT count(*) FROM auth.users
      WHERE deleted_at IS NULL AND coalesce(is_anonymous, false) = false
    ),
    'accounts_active_last_30_days', (
      SELECT count(*) FROM auth.users
      WHERE deleted_at IS NULL AND coalesce(is_anonymous, false) = false
        AND last_sign_in_at >= now() - interval '30 days'
    ),
    'merchant_accounts', (
      SELECT count(DISTINCT owner_id) FROM public.shops WHERE owner_id IS NOT NULL
    ),
    'customers_with_orders', (
      SELECT count(DISTINCT regexp_replace(customer_phone, '[^0-9]', '', 'g'))
      FROM public.orders
      WHERE customer_phone IS NOT NULL
        AND regexp_replace(customer_phone, '[^0-9]', '', 'g') <> ''
    ),
    'whatsapp_customer_profiles', (
      SELECT count(DISTINCT sender_hash)
      FROM (
        SELECT e.sender_hash
        FROM private.whatsapp_webhook_events e
        WHERE e.receiver_phone_number_id IN (
          SELECT c.phone_number_id FROM private.whatsapp_shop_connections c
          WHERE c.phone_number_id IS NOT NULL
        )
        UNION
        SELECT p.sender_hash
        FROM private.whatsapp_customer_language_preferences p
        WHERE p.phone_number_id IN (
          SELECT c.phone_number_id FROM private.whatsapp_shop_connections c
          WHERE c.phone_number_id IS NOT NULL
        )
        UNION
        SELECT p.sender_hash
        FROM private.whatsapp_customer_notification_preferences p
        JOIN private.whatsapp_shop_connections c ON c.shop_id = p.shop_id
        WHERE c.phone_number_id IS NOT NULL
        UNION
        SELECT f.sender_hash
        FROM private.whatsapp_checkout_flow_sessions f
        WHERE f.phone_number_id IN (
          SELECT c.phone_number_id FROM private.whatsapp_shop_connections c
          WHERE c.phone_number_id IS NOT NULL
        )
        UNION
        SELECT d.sender_hash
        FROM private.whatsapp_order_delivery_sessions d
        WHERE d.phone_number_id IN (
          SELECT c.phone_number_id FROM private.whatsapp_shop_connections c
          WHERE c.phone_number_id IS NOT NULL
        )
      ) AS customer_identities
      WHERE sender_hash IS NOT NULL AND sender_hash <> ''
    ),
    'whatsapp_customers_active_last_30_days', (
      SELECT count(DISTINCT e.sender_hash)
      FROM private.whatsapp_webhook_events e
      WHERE e.receiver_phone_number_id IN (
        SELECT c.phone_number_id FROM private.whatsapp_shop_connections c
        WHERE c.phone_number_id IS NOT NULL
      )
        AND e.sender_hash IS NOT NULL AND e.sender_hash <> ''
        AND e.received_at >= now() - interval '30 days'
    ),
    'generated_at', now(),
    'window_days', 30
  );
$function$;