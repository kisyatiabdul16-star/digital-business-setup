-- WhatsApp-confirmed partial order dispatch.
-- Customer sale payments remain outside Khan Digital.
CREATE OR REPLACE FUNCTION public.whatsapp_manager_apply_partial_dispatch(p_sender_hash text, p_order_id uuid, p_request_id uuid, p_items jsonb, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_shop_id uuid;
  v_actor_user_id uuid;
  v_item jsonb;
  v_order_item_id uuid;
  v_qty bigint;
  v_already_dispatched bigint;
  v_reserved bigint;
  v_remaining bigint;
  v_take bigint;
  v_balance record;
  v_applied bigint:=0;
  v_result jsonb:='[]'::jsonb;
  v_existing jsonb;
  v_item_qty bigint;
begin
  if coalesce(current_setting('request.jwt.claim.role',true),'') <> 'service_role' then
    raise exception 'Service role required' using errcode='42501';
  end if;
  select c.shop_id,c.user_id into v_shop_id,v_actor_user_id
  from public.whatsapp_manager_context(p_sender_hash) c
  where c.operator_role in ('owner','manager')
  limit 1;
  if not found then raise exception 'Permission denied' using errcode='42501'; end if;
  if p_order_id is null or p_request_id is null or p_items is null
     or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then
    raise exception 'Order, request id and non-empty item array are required';
  end if;

  select o.shop_id into v_shop_id
  from public.orders o
  where o.id=p_order_id and o.shop_id=v_shop_id and o.status='confirmed'
  for update;
  if not found then raise exception 'Confirmed order not found or access denied'; end if;

  if (select count(*) from jsonb_array_elements(p_items))
     <> (select count(distinct value->>'order_item_id') from jsonb_array_elements(p_items)) then
    raise exception 'Duplicate order_item_id in one dispatch request';
  end if;

  if exists(select 1 from private.order_fulfillment_item_events e
    where e.shop_id=v_shop_id and e.order_id=p_order_id and e.request_id=p_request_id) then
    select jsonb_agg(jsonb_build_object(
      'order_item_id',e.order_item_id,
      'quantity_dispatched',e.quantity_dispatched,
      'quantity_damaged',e.quantity_damaged,
      'quantity_lost',e.quantity_lost
    )) into v_existing
    from private.order_fulfillment_item_events e
    where e.shop_id=v_shop_id and e.order_id=p_order_id and e.request_id=p_request_id;
    return jsonb_build_object('status','already_applied','items',coalesce(v_existing,'[]'::jsonb));
  end if;

  for v_item in select value from jsonb_array_elements(p_items) loop
    v_order_item_id := (v_item->>'order_item_id')::uuid;
    v_qty := (v_item->>'quantity_dispatched')::bigint;
    if v_order_item_id is null or v_qty is null or v_qty<=0
       or coalesce((v_item->>'quantity_damaged')::bigint,0)<>0
       or coalesce((v_item->>'quantity_lost')::bigint,0)<>0 then
      raise exception 'Invalid good-unit dispatch quantities';
    end if;

    select oi.quantity into v_item_qty
    from public.order_items oi
    where oi.id=v_order_item_id and oi.order_id=p_order_id
      and oi.inventory_tracking_enabled_at_creation=true
    for update;
    if not found then raise exception 'Tracked order item not found'; end if;

    select coalesce(sum(e.quantity_dispatched),0)::bigint into v_already_dispatched
    from private.order_fulfillment_item_events e
    where e.shop_id=v_shop_id and e.order_id=p_order_id and e.order_item_id=v_order_item_id;
    if v_already_dispatched+v_qty>v_item_qty then raise exception 'Dispatch exceeds ordered quantity'; end if;

    select coalesce(sum(m.delta_reserved),0)::bigint into v_reserved
    from private.inventory_movements m
    where m.shop_id=v_shop_id and m.reference_type='order' and m.reference_id=p_order_id
      and m.order_item_id=v_order_item_id
      and m.movement_type in ('reserve','release','sale_commit');
    if v_qty>v_reserved then raise exception 'Dispatch quantity exceeds outstanding reservation'; end if;

    v_remaining:=v_qty;
    for v_balance in
      select m.location_id,m.product_id,m.variant_id,sum(m.delta_reserved)::bigint outstanding
      from private.inventory_movements m
      where m.shop_id=v_shop_id and m.reference_type='order'
        and m.reference_id=p_order_id and m.order_item_id=v_order_item_id
        and m.movement_type in ('reserve','release','sale_commit')
      group by m.location_id,m.product_id,m.variant_id
      having sum(m.delta_reserved)>0
      order by m.location_id,m.product_id,m.variant_id nulls first
    loop
      exit when v_remaining=0;
      v_take:=least(v_remaining,v_balance.outstanding);
      if v_balance.variant_id is not null then
        update private.inventory_variant_balances
        set on_hand=on_hand-v_take,reserved=reserved-v_take,updated_at=now()
        where shop_id=v_shop_id and location_id=v_balance.location_id
          and product_id=v_balance.product_id and variant_id=v_balance.variant_id
          and on_hand>=v_take and reserved>=v_take;
      else
        update private.inventory_balances
        set on_hand=on_hand-v_take,reserved=reserved-v_take,updated_at=now()
        where shop_id=v_shop_id and location_id=v_balance.location_id
          and product_id=v_balance.product_id and on_hand>=v_take and reserved>=v_take;
      end if;
      if not found then raise exception 'Inventory balance does not cover reserved dispatch quantity'; end if;

      insert into private.inventory_movements(
        shop_id,location_id,product_id,variant_id,movement_type,quantity,
        delta_on_hand,delta_reserved,reference_type,reference_id,request_id,
        note,order_item_id,actor_user_id
      ) values (
        v_shop_id,v_balance.location_id,v_balance.product_id,v_balance.variant_id,
        'sale_commit',v_take,-v_take,-v_take,'order',p_order_id,gen_random_uuid(),
        'WhatsApp partial dispatch',v_order_item_id,v_actor_user_id
      );
      v_remaining:=v_remaining-v_take;
    end loop;
    if v_remaining<>0 then raise exception 'Reservation allocation is incomplete'; end if;

    insert into private.order_fulfillment_item_events(
      shop_id,order_id,order_item_id,request_id,event_type,
      quantity_dispatched,quantity_damaged,quantity_lost,note,actor_user_id
    ) values (
      v_shop_id,p_order_id,v_order_item_id,p_request_id,'dispatch',
      v_qty,0,0,nullif(btrim(p_note),''),v_actor_user_id
    );

    v_applied:=v_applied+v_qty;
    v_result:=v_result||jsonb_build_array(jsonb_build_object(
      'order_item_id',v_order_item_id,
      'quantity_dispatched',v_qty,
      'quantity_damaged',0,
      'quantity_lost',0,
      'remaining_to_dispatch',v_item_qty-v_already_dispatched-v_qty
    ));
  end loop;

  return jsonb_build_object(
    'status','applied','order_id',p_order_id,
    'quantity_committed',v_applied,'items',v_result,
    'note','Only good dispatched units committed; no customer sale payment handled.'
  );
end;
$function$


CREATE OR REPLACE FUNCTION public.whatsapp_manager_confirm_partial_dispatch(p_sender_hash text, p_confirmation_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_session private.whatsapp_command_sessions%rowtype;
  v_user_id uuid;
  v_role text;
  v_order_id uuid;
  v_result jsonb;
  v_request_id uuid;
begin
  if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or p_confirmation_hash is null or p_confirmation_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid dispatch confirmation' using errcode='22023';
  end if;

  select s.* into v_session
  from private.whatsapp_command_sessions s
  where s.sender_hash=p_sender_hash
    and s.confirmation_hash=p_confirmation_hash
    and s.action_type='update_fulfillment'
    and s.action_payload->>'action_kind'='partial_dispatch'
    and s.status='pending'
  for update;
  if not found then
    return jsonb_build_object('success',false,'reason','confirmation_not_found');
  end if;
  if v_session.expires_at<=now() then
    update private.whatsapp_command_sessions set status='expired' where id=v_session.id;
    return jsonb_build_object('success',false,'reason','confirmation_expired');
  end if;

  select c.user_id,c.operator_role into v_user_id,v_role
  from public.whatsapp_manager_context(p_sender_hash) c
  where c.shop_id=v_session.shop_id
    and c.operator_role in ('owner','manager')
  limit 1;
  if not found then
    update private.whatsapp_command_sessions set status='failed' where id=v_session.id;
    return jsonb_build_object('success',false,'reason','permission_denied');
  end if;

  v_order_id := (v_session.action_payload->>'order_id')::uuid;
  if not exists(
    select 1 from public.orders o
    where o.id=v_order_id and o.shop_id=v_session.shop_id and o.status='confirmed'
    for update
  ) then
    update private.whatsapp_command_sessions set status='failed' where id=v_session.id;
    return jsonb_build_object('success',false,'reason','order_changed');
  end if;

  v_request_id := v_session.id;
  v_result := public.whatsapp_manager_apply_partial_dispatch(
    p_sender_hash,v_order_id,v_request_id,
    v_session.action_payload->'items',
    v_session.action_payload->>'note'
  );

  update private.whatsapp_command_sessions
  set status='executed',executed_at=now()
  where id=v_session.id;

  insert into private.whatsapp_command_audit(
    shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
  ) values (
    v_session.shop_id,v_user_id,p_sender_hash,v_session.id,
    'partial_order_dispatch','success',v_order_id,
    jsonb_build_object('order_reference',v_session.action_payload->>'order_reference',
      'items',v_session.action_payload->'items')
  );

  return jsonb_build_object(
    'success',true,
    'order_reference',v_session.action_payload->>'order_reference',
    'dispatch',v_result
  );
exception when others then
  if v_session.id is not null then
    update private.whatsapp_command_sessions
    set status='failed'
    where id=v_session.id and status='pending';
  end if;
  raise;
end;
$function$


CREATE OR REPLACE FUNCTION public.whatsapp_manager_prepare_partial_dispatch(p_sender_hash text, p_order_reference text, p_items jsonb, p_note text, p_confirmation_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_shop_id uuid;
  v_role text;
  v_order_id uuid;
  v_reference text;
  v_item jsonb;
  v_item_id uuid;
  v_qty bigint;
  v_remaining bigint;
  v_name text;
  v_payload jsonb;
  v_expires_at timestamptz;
begin
  if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or p_confirmation_hash is null or p_confirmation_hash !~ '^[0-9a-f]{64}$'
     or p_order_reference is null or char_length(btrim(p_order_reference)) not between 3 and 80
     or p_items is null or jsonb_typeof(p_items)<>'array'
     or jsonb_array_length(p_items)=0 or jsonb_array_length(p_items)>30 then
    raise exception 'Invalid partial dispatch request' using errcode='22023';
  end if;

  select c.shop_id,c.operator_role into v_shop_id,v_role
  from public.whatsapp_manager_context(p_sender_hash) c
  where c.operator_role in ('owner','manager')
  limit 1;
  if not found then raise exception 'Permission denied' using errcode='42501'; end if;

  select o.id,o.order_reference into v_order_id,v_reference
  from public.orders o
  where o.shop_id=v_shop_id
    and upper(o.order_reference)=upper(btrim(p_order_reference))
    and o.status='confirmed'
  for update;
  if not found then raise exception 'Confirmed order not found'; end if;

  if (select count(*) from jsonb_array_elements(p_items))
     <> (select count(distinct value->>'order_item_id') from jsonb_array_elements(p_items)) then
    raise exception 'Duplicate order_item_id in dispatch request';
  end if;

  v_payload := jsonb_build_object(
    'action_kind','partial_dispatch',
    'order_id',v_order_id,
    'order_reference',v_reference,
    'items',p_items,
    'note',left(coalesce(p_note,''),500)
  );

  for v_item in select value from jsonb_array_elements(p_items) loop
    if coalesce(v_item->>'order_item_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       or coalesce(v_item->>'quantity_dispatched','') !~ '^[1-9][0-9]*$'
       or coalesce(v_item->>'quantity_damaged','0') <> '0'
       or coalesce(v_item->>'quantity_lost','0') <> '0' then
      raise exception 'WhatsApp dispatch currently accepts good units only; damaged/lost units require a separate exception record';
    end if;
    v_item_id := (v_item->>'order_item_id')::uuid;
    v_qty := (v_item->>'quantity_dispatched')::bigint;
    select oi.product_name_snapshot into v_name
    from public.order_items oi
    where oi.id=v_item_id and oi.order_id=v_order_id
      and oi.inventory_tracking_enabled_at_creation=true;
    if not found then raise exception 'Tracked order item not found'; end if;
    select greatest(0,oi.quantity-coalesce(sum(ev.quantity_dispatched),0))::bigint
      into v_remaining
    from public.order_items oi
    left join private.order_fulfillment_item_events ev
      on ev.shop_id=v_shop_id and ev.order_id=v_order_id and ev.order_item_id=oi.id
    where oi.id=v_item_id
    group by oi.quantity;
    if v_qty>v_remaining then raise exception 'Dispatch exceeds remaining ordered quantity for %',v_name; end if;
  end loop;

  insert into private.whatsapp_command_sessions(
    shop_id,sender_hash,action_type,action_payload,confirmation_hash
  ) values (
    v_shop_id,p_sender_hash,'update_fulfillment',v_payload,p_confirmation_hash
  ) returning expires_at into v_expires_at;

  return jsonb_build_object(
    'order_reference',v_reference,
    'items',p_items,
    'expires_at',v_expires_at,
    'requires_confirmation',true,
    'note','Good units only. Damaged/lost exception handling is separate.'
  );
end;
$function$

revoke all on function public.whatsapp_manager_prepare_partial_dispatch(text,text,jsonb,text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_confirm_partial_dispatch(text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_apply_partial_dispatch(text,uuid,uuid,jsonb,text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_prepare_partial_dispatch(text,text,jsonb,text,text) to service_role;
grant execute on function public.whatsapp_manager_confirm_partial_dispatch(text,text) to service_role;
grant execute on function public.whatsapp_manager_apply_partial_dispatch(text,uuid,uuid,jsonb,text) to service_role;
