-- Variant-aware supplier claims, replacements and returns.
alter table private.whatsapp_supplier_claims add column if not exists variant_id uuid, add column if not exists variant_name_snapshot text;
alter table private.whatsapp_supplier_claim_replacements add column if not exists variant_id uuid;
alter table private.whatsapp_supplier_claim_returns add column if not exists variant_id uuid;
alter table private.whatsapp_supplier_claims add constraint whatsapp_supplier_claims_variant_fk foreign key (variant_id) references private.product_variants(id) on delete restrict;
alter table private.whatsapp_supplier_claim_replacements add constraint whatsapp_supplier_claim_replacements_variant_fk foreign key (variant_id) references private.product_variants(id) on delete restrict;
alter table private.whatsapp_supplier_claim_returns add constraint whatsapp_supplier_claim_returns_variant_fk foreign key (variant_id) references private.product_variants(id) on delete restrict;
create index if not exists whatsapp_supplier_claims_variant_idx on private.whatsapp_supplier_claims(shop_id,variant_id) where variant_id is not null;
create index if not exists whatsapp_supplier_claim_replacements_variant_idx on private.whatsapp_supplier_claim_replacements(shop_id,variant_id) where variant_id is not null;
create index if not exists whatsapp_supplier_claim_returns_variant_idx on private.whatsapp_supplier_claim_returns(shop_id,variant_id) where variant_id is not null;

create or replace function public.whatsapp_open_supplier_claim(p_shop_id uuid,p_order_reference text,p_product_name text,p_quantity bigint,p_claim_reason text,p_request_id uuid,p_actor_user_id uuid default null)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_po private.whatsapp_purchase_orders%rowtype; v_item private.whatsapp_purchase_order_items%rowtype; v_receipt private.whatsapp_purchase_receipts%rowtype; v_damaged bigint; v_claimed bigint; v_claim_id uuid; v_reference text;
begin
 if p_shop_id is null or p_request_id is null or p_quantity is null or p_quantity not between 1 and 1000000000 or p_order_reference is null or length(btrim(p_order_reference)) not between 3 and 40 or p_product_name is null or length(btrim(p_product_name)) not between 1 and 200 or p_claim_reason is null or length(btrim(p_claim_reason)) not between 3 and 500 then raise exception 'Invalid supplier claim request'; end if;
 if exists(select 1 from private.whatsapp_supplier_claims where shop_id=p_shop_id and request_id=p_request_id) then select id,claim_reference into v_claim_id,v_reference from private.whatsapp_supplier_claims where shop_id=p_shop_id and request_id=p_request_id; return jsonb_build_object('success',true,'duplicate',true,'claim_id',v_claim_id,'reference',v_reference); end if;
 select * into v_po from private.whatsapp_purchase_orders where shop_id=p_shop_id and order_reference=upper(btrim(p_order_reference)) for update;
 if not found then raise exception 'Purchase order not found'; end if;
 select * into v_item from private.whatsapp_purchase_order_items where shop_id=p_shop_id and purchase_order_id=v_po.id and lower(btrim(product_name_snapshot))=lower(btrim(p_product_name)) and variant_id is null for update;
 if not found then
  if exists(select 1 from private.whatsapp_purchase_order_items i where i.shop_id=p_shop_id and i.purchase_order_id=v_po.id and lower(btrim(i.product_name_snapshot))=lower(btrim(p_product_name)) and i.variant_id is not null) then raise exception 'Variant required for supplier claim'; end if;
  raise exception 'Product not found in purchase order';
 end if;
 select * into v_receipt from private.whatsapp_purchase_receipts where shop_id=p_shop_id and purchase_order_id=v_po.id and purchase_order_item_id=v_item.id and quantity_damaged>0 order by received_at desc,id desc limit 1 for update;
 if not found then raise exception 'No damaged inspected receipt found for this product'; end if;
 v_damaged:=v_receipt.quantity_damaged;
 select coalesce(sum(quantity_claimed),0) into v_claimed from private.whatsapp_supplier_claims where shop_id=p_shop_id and source_receipt_id=v_receipt.id;
 if p_quantity>v_damaged-v_claimed then raise exception 'Claim quantity exceeds unclaimed damaged units'; end if;
 v_reference:='SC-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,8));
 insert into private.whatsapp_supplier_claims(shop_id,claim_reference,supplier_id,purchase_order_id,purchase_order_item_id,source_receipt_id,quantity_claimed,claim_reason,created_by,request_id)
 values(p_shop_id,v_reference,v_po.supplier_id,v_po.id,v_item.id,v_receipt.id,p_quantity,btrim(p_claim_reason),p_actor_user_id,p_request_id) returning id into v_claim_id;
 insert into private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,to_status,note,actor_user_id,request_id) values(p_shop_id,v_claim_id,'opened','open',btrim(p_claim_reason),p_actor_user_id,p_request_id);
 return jsonb_build_object('success',true,'duplicate',false,'claim_id',v_claim_id,'reference',v_reference,'supplier',(select supplier_name from private.whatsapp_suppliers where id=v_po.supplier_id),'purchase_order',v_po.order_reference,'product',v_item.product_name_snapshot,'quantity_claimed',p_quantity,'remaining_damaged_units',v_damaged-v_claimed-p_quantity,'status','open');
end;
$function$;

create or replace function public.whatsapp_open_variant_supplier_claim(p_sender_hash text,p_order_reference text,p_product_name text,p_variant_name text,p_quantity bigint,p_claim_reason text,p_request_id uuid)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_shop_id uuid; v_user_id uuid; v_role text; v_po private.whatsapp_purchase_orders%rowtype; v_item private.whatsapp_purchase_order_items%rowtype; v_receipt private.whatsapp_purchase_receipts%rowtype; v_damaged bigint; v_claimed bigint; v_claim_id uuid; v_reference text; v_existing private.whatsapp_supplier_claims%rowtype;
begin
 if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$' or p_request_id is null or length(btrim(coalesce(p_order_reference,''))) not between 3 and 40 or length(btrim(coalesce(p_product_name,''))) not between 1 and 200 or length(btrim(coalesce(p_variant_name,''))) not between 1 and 120 or p_quantity is null or p_quantity not between 1 and 1000000000 or length(btrim(coalesce(p_claim_reason,''))) not between 3 and 500 then raise exception 'Invalid variant supplier claim request'; end if;
 select c.shop_id,c.user_id,c.operator_role into v_shop_id,v_user_id,v_role from public.whatsapp_manager_context(p_sender_hash) c;
 if v_shop_id is null or v_role not in ('owner','manager') then raise exception 'Active owner or manager required'; end if;
 select * into v_existing from private.whatsapp_supplier_claims c where c.shop_id=v_shop_id and c.request_id=p_request_id;
 if found then
  if v_existing.variant_id is null or v_existing.quantity_claimed<>p_quantity or v_existing.claim_reason<>btrim(p_claim_reason) then raise exception 'Request ID already used with different variant claim details'; end if;
  return jsonb_build_object('success',true,'duplicate',true,'claim_id',v_existing.id,'reference',v_existing.claim_reference);
 end if;
 select * into v_po from private.whatsapp_purchase_orders po where po.shop_id=v_shop_id and po.order_reference=upper(btrim(p_order_reference)) for update;
 if not found then raise exception 'Purchase order not found'; end if;
 select * into v_item from private.whatsapp_purchase_order_items i where i.shop_id=v_shop_id and i.purchase_order_id=v_po.id and lower(btrim(i.product_name_snapshot))=lower(btrim(p_product_name)) and lower(btrim(coalesce(i.variant_name_snapshot,'')))=lower(btrim(p_variant_name)) and i.variant_id is not null for update;
 if not found then raise exception 'Product variant not found in purchase order'; end if;
 select * into v_receipt from private.whatsapp_purchase_receipts r where r.shop_id=v_shop_id and r.purchase_order_id=v_po.id and r.purchase_order_item_id=v_item.id and r.variant_id=v_item.variant_id and r.quantity_damaged>0 order by r.received_at desc,r.id desc limit 1 for update;
 if not found then raise exception 'No damaged inspected variant receipt found'; end if;
 v_damaged:=v_receipt.quantity_damaged;
 select coalesce(sum(c.quantity_claimed),0) into v_claimed from private.whatsapp_supplier_claims c where c.shop_id=v_shop_id and c.source_receipt_id=v_receipt.id;
 if p_quantity>v_damaged-v_claimed then raise exception 'Claim quantity exceeds unclaimed damaged variant units'; end if;
 v_reference:='SC-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,8));
 insert into private.whatsapp_supplier_claims(shop_id,claim_reference,supplier_id,purchase_order_id,purchase_order_item_id,source_receipt_id,quantity_claimed,claim_reason,created_by,request_id,variant_id,variant_name_snapshot)
 values(v_shop_id,v_reference,v_po.supplier_id,v_po.id,v_item.id,v_receipt.id,p_quantity,btrim(p_claim_reason),v_user_id,p_request_id,v_item.variant_id,v_item.variant_name_snapshot) returning id into v_claim_id;
 insert into private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,to_status,note,actor_user_id,request_id) values(v_shop_id,v_claim_id,'opened','open',btrim(p_claim_reason),v_user_id,p_request_id);
 return jsonb_build_object('success',true,'duplicate',false,'claim_id',v_claim_id,'reference',v_reference,'supplier',(select s.supplier_name from private.whatsapp_suppliers s where s.id=v_po.supplier_id),'purchase_order',v_po.order_reference,'product',v_item.product_name_snapshot,'variant',v_item.variant_name_snapshot,'quantity_claimed',p_quantity,'remaining_damaged_units',v_damaged-v_claimed-p_quantity,'status','open');
end;
$function$;

create or replace function public.whatsapp_receive_supplier_claim_replacement(p_shop_id uuid,p_claim_reference text,p_location_name text,p_quantity bigint,p_quantity_damaged bigint,p_note text,p_request_id uuid,p_actor_user_id uuid default null)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_claim private.whatsapp_supplier_claims%rowtype; v_item private.whatsapp_purchase_order_items%rowtype; v_location_id uuid; v_good bigint; v_old_good bigint; v_status text; v_replacement private.whatsapp_supplier_claim_replacements%rowtype; v_balance private.inventory_balances%rowtype; v_variant_balance private.inventory_variant_balances%rowtype; v_on_hand bigint; v_blocked bigint; v_available bigint;
begin
 if p_shop_id is null or p_request_id is null or p_quantity is null or p_quantity not between 1 and 1000000000 or p_quantity_damaged is null or p_quantity_damaged<0 or p_quantity_damaged>p_quantity or p_location_name is null or length(btrim(p_location_name)) not between 1 and 120 or p_note is null or length(btrim(p_note)) not between 3 and 500 then raise exception 'Invalid replacement receipt'; end if;
 select * into v_claim from private.whatsapp_supplier_claims where shop_id=p_shop_id and claim_reference=upper(btrim(p_claim_reference)) for update;
 if not found then raise exception 'Supplier claim not found'; end if;
 select * into v_item from private.whatsapp_purchase_order_items where id=v_claim.purchase_order_item_id and shop_id=p_shop_id;
 if not found then raise exception 'Claim purchase order item not found'; end if;
 select * into v_replacement from private.whatsapp_supplier_claim_replacements where shop_id=p_shop_id and request_id=p_request_id;
 if found then
  if v_replacement.claim_id<>v_claim.id or v_replacement.quantity_received<>p_quantity or v_replacement.quantity_damaged<>p_quantity_damaged or v_replacement.replacement_note<>btrim(p_note) or v_replacement.variant_id is distinct from v_item.variant_id then raise exception 'Request ID already used with different replacement details'; end if;
  return jsonb_build_object('success',true,'duplicate',true,'reference',v_claim.claim_reference,'status',v_claim.status);
 end if;
 if v_claim.status<>'supplier_accepted' or v_claim.expected_resolution<>'replacement' then raise exception 'Only accepted replacement claims can receive replacement goods'; end if;
 select id into v_location_id from private.inventory_locations where shop_id=p_shop_id and is_active=true and lower(btrim(name))=lower(btrim(p_location_name)) for update;
 if v_location_id is null then raise exception 'Active inventory location not found'; end if;
 v_good:=p_quantity-p_quantity_damaged;
 select coalesce(sum(quantity_received-quantity_damaged),0) into v_old_good from private.whatsapp_supplier_claim_replacements where shop_id=p_shop_id and claim_id=v_claim.id;
 if v_good+v_old_good>v_claim.quantity_claimed then raise exception 'Good replacement quantity exceeds outstanding claim quantity'; end if;
 if v_item.variant_id is not null then
  insert into private.inventory_variant_balances(shop_id,location_id,product_id,variant_id,on_hand,reserved,blocked) values(p_shop_id,v_location_id,v_item.product_id,v_item.variant_id,0,0,0) on conflict(shop_id,location_id,variant_id) do nothing;
  select * into v_variant_balance from private.inventory_variant_balances where shop_id=p_shop_id and location_id=v_location_id and variant_id=v_item.variant_id for update;
  update private.inventory_variant_balances set on_hand=on_hand+p_quantity,blocked=blocked+p_quantity_damaged,updated_at=now() where id=v_variant_balance.id returning on_hand,blocked,available into v_on_hand,v_blocked,v_available;
 else
  insert into private.inventory_product_settings(shop_id,product_id,tracking_enabled) values(p_shop_id,v_item.product_id,true) on conflict(shop_id,product_id) do update set tracking_enabled=true,updated_at=now();
  insert into private.inventory_balances(shop_id,location_id,product_id,on_hand,blocked) values(p_shop_id,v_location_id,v_item.product_id,0,0) on conflict(location_id,product_id) do nothing;
  update private.inventory_balances set on_hand=on_hand+p_quantity,blocked=blocked+p_quantity_damaged,updated_at=now() where shop_id=p_shop_id and location_id=v_location_id and product_id=v_item.product_id returning on_hand,blocked,available into v_on_hand,v_blocked,v_available;
 end if;
 insert into private.whatsapp_supplier_claim_replacements(shop_id,claim_id,location_id,quantity_received,quantity_damaged,replacement_note,request_id,actor_user_id,variant_id)
 values(p_shop_id,v_claim.id,v_location_id,p_quantity,p_quantity_damaged,btrim(p_note),p_request_id,p_actor_user_id,v_item.variant_id);
 insert into private.inventory_movements(shop_id,location_id,product_id,variant_id,movement_type,quantity,delta_on_hand,delta_blocked,reference_type,reference_id,request_id,actor_user_id,note)
 values(p_shop_id,v_location_id,v_item.product_id,v_item.variant_id,'receive',p_quantity,p_quantity,p_quantity_damaged,'supplier_claim',v_claim.id,p_request_id,p_actor_user_id,'Supplier replacement received for claim '||v_claim.claim_reference||'; variant='||coalesce(v_item.variant_name_snapshot,'legacy')||'; good='||v_good||'; damaged='||p_quantity_damaged||'; '||btrim(p_note));
 insert into private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,from_status,to_status,note,actor_user_id,request_id) values(p_shop_id,v_claim.id,'replacement_received',v_claim.status,v_claim.status,btrim(p_note),p_actor_user_id,p_request_id);
 v_status:=v_claim.status;
 if v_old_good+v_good=v_claim.quantity_claimed then
  update private.whatsapp_supplier_claims set status='settled',settlement_note='Replacement goods received and inspected: '||btrim(p_note),settled_at=now(),updated_at=now() where id=v_claim.id;
  insert into private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,from_status,to_status,resolution_method,note,actor_user_id,request_id) values(p_shop_id,v_claim.id,'settled','supplier_accepted','settled','replacement','Replacement quantity fulfilled',p_actor_user_id,gen_random_uuid());
  v_status:='settled';
 end if;
 return jsonb_build_object('success',true,'duplicate',false,'reference',v_claim.claim_reference,'quantity_received_now',p_quantity,'quantity_good_now',v_good,'quantity_damaged_now',p_quantity_damaged,'good_replacements_total',v_old_good+v_good,'quantity_claimed',v_claim.quantity_claimed,'status',v_status,'location',p_location_name,'on_hand',v_on_hand,'blocked',v_blocked,'available',v_available,'variant',v_item.variant_name_snapshot);
end;
$function$;

create or replace function public.whatsapp_return_supplier_claim_goods(p_shop_id uuid,p_claim_reference text,p_quantity bigint,p_note text,p_request_id uuid,p_actor_user_id uuid default null)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_claim private.whatsapp_supplier_claims%rowtype; v_receipt private.whatsapp_purchase_receipts%rowtype; v_item private.whatsapp_purchase_order_items%rowtype; v_returned bigint; v_balance private.inventory_balances%rowtype; v_variant_balance private.inventory_variant_balances%rowtype; v_on_hand bigint; v_blocked bigint; v_existing private.whatsapp_supplier_claim_returns%rowtype;
begin
 if p_shop_id is null or p_request_id is null or p_quantity is null or p_quantity not between 1 and 1000000000 or p_note is null or length(btrim(p_note)) not between 3 and 500 then raise exception 'Invalid supplier return request'; end if;
 select * into v_claim from private.whatsapp_supplier_claims where shop_id=p_shop_id and claim_reference=upper(btrim(p_claim_reference)) for update;
 if not found then raise exception 'Supplier claim not found'; end if;
 select * into v_receipt from private.whatsapp_purchase_receipts where id=v_claim.source_receipt_id and shop_id=p_shop_id;
 if not found then raise exception 'Source receipt not found'; end if;
 select * into v_item from private.whatsapp_purchase_order_items where id=v_claim.purchase_order_item_id and shop_id=p_shop_id;
 if not found then raise exception 'Claim purchase order item not found'; end if;
 select * into v_existing from private.whatsapp_supplier_claim_returns where shop_id=p_shop_id and request_id=p_request_id;
 if found then
  if v_existing.claim_id<>v_claim.id or v_existing.quantity_returned<>p_quantity or v_existing.return_note<>btrim(p_note) or v_existing.variant_id is distinct from v_item.variant_id then raise exception 'Request ID already used with different return details'; end if;
  return jsonb_build_object('success',true,'duplicate',true,'reference',v_claim.claim_reference);
 end if;
 if v_claim.status<>'supplier_accepted' then raise exception 'Supplier must accept claim before goods are returned'; end if;
 select coalesce(sum(quantity_returned),0) into v_returned from private.whatsapp_supplier_claim_returns where shop_id=p_shop_id and claim_id=v_claim.id;
 if p_quantity>v_claim.quantity_claimed-v_returned then raise exception 'Return quantity exceeds unreturned claimed quantity'; end if;
 if v_item.variant_id is not null then
  select * into v_variant_balance from private.inventory_variant_balances where shop_id=p_shop_id and location_id=v_receipt.location_id and product_id=v_item.product_id and variant_id=v_item.variant_id for update;
  if not found or v_variant_balance.blocked<p_quantity or v_variant_balance.on_hand<p_quantity then raise exception 'Blocked variant inventory is insufficient at the source location'; end if;
  update private.inventory_variant_balances set on_hand=on_hand-p_quantity,blocked=blocked-p_quantity,updated_at=now() where id=v_variant_balance.id returning on_hand,blocked into v_on_hand,v_blocked;
 else
  select * into v_balance from private.inventory_balances where shop_id=p_shop_id and location_id=v_receipt.location_id and product_id=v_item.product_id for update;
  if not found or v_balance.blocked<p_quantity or v_balance.on_hand<p_quantity then raise exception 'Blocked inventory is insufficient at the source location'; end if;
  update private.inventory_balances set on_hand=on_hand-p_quantity,blocked=blocked-p_quantity,updated_at=now() where id=v_balance.id returning on_hand,blocked into v_on_hand,v_blocked;
 end if;
 insert into private.whatsapp_supplier_claim_returns(shop_id,claim_id,source_receipt_id,quantity_returned,return_note,request_id,actor_user_id,variant_id)
 values(p_shop_id,v_claim.id,v_receipt.id,p_quantity,btrim(p_note),p_request_id,p_actor_user_id,v_item.variant_id);
 insert into private.inventory_movements(shop_id,location_id,product_id,variant_id,movement_type,quantity,delta_on_hand,delta_blocked,reference_type,reference_id,request_id,actor_user_id,note)
 values(p_shop_id,v_receipt.location_id,v_item.product_id,v_item.variant_id,'adjustment_out',p_quantity,-p_quantity,-p_quantity,'supplier_claim',v_claim.id,p_request_id,p_actor_user_id,'Damaged goods returned to supplier; claim '||v_claim.claim_reference||'; variant='||coalesce(v_item.variant_name_snapshot,'legacy')||'; '||btrim(p_note));
 insert into private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,from_status,to_status,note,actor_user_id,request_id)
 values(p_shop_id,v_claim.id,'goods_returned',v_claim.status,v_claim.status,btrim(p_note),p_actor_user_id,p_request_id);
 return jsonb_build_object('success',true,'reference',v_claim.claim_reference,'quantity_returned_now',p_quantity,'quantity_returned_total',v_returned+p_quantity,'quantity_claimed',v_claim.quantity_claimed,'on_hand_after',v_on_hand,'blocked_after',v_blocked,'variant',v_item.variant_name_snapshot);
end;
$function$;

create or replace function public.whatsapp_supplier_claim_snapshot(p_shop_id uuid)
returns jsonb language plpgsql stable security definer set search_path=''
as $function$
declare v_result jsonb;
begin
 if p_shop_id is null or not exists(select 1 from public.shops where id=p_shop_id) then raise exception 'A valid shop is required'; end if;
 select jsonb_build_object(
  'generated_at',now(),'shop_id',p_shop_id,
  'open_count',count(*) filter(where c.status='open'),
  'accepted_count',count(*) filter(where c.status='supplier_accepted'),
  'rejected_count',count(*) filter(where c.status='supplier_rejected'),
  'settled_count',count(*) filter(where c.status='settled'),
  'claims',coalesce(jsonb_agg(jsonb_build_object(
   'reference',c.claim_reference,'supplier',s.supplier_name,'purchase_order',po.order_reference,
   'product',i.product_name_snapshot,'variant',coalesce(c.variant_name_snapshot,i.variant_name_snapshot),
   'quantity_claimed',c.quantity_claimed,'reason',c.claim_reason,'status',c.status,
   'expected_resolution',c.expected_resolution,'created_at',c.created_at,
   'supplier_response_note',c.supplier_response_note,'settlement_note',c.settlement_note,
   'quantity_returned',coalesce((select sum(r.quantity_returned) from private.whatsapp_supplier_claim_returns r where r.shop_id=c.shop_id and r.claim_id=c.id),0),
   'replacement_good_units',coalesce((select sum(x.quantity_received-x.quantity_damaged) from private.whatsapp_supplier_claim_replacements x where x.shop_id=c.shop_id and x.claim_id=c.id),0),
   'replacement_damaged_units',coalesce((select sum(x.quantity_damaged) from private.whatsapp_supplier_claim_replacements x where x.shop_id=c.shop_id and x.claim_id=c.id),0)
  ) order by c.created_at desc) filter(where c.id is not null),'[]'::jsonb),
  'read_only',true
 ) into v_result
 from private.whatsapp_supplier_claims c
 join private.whatsapp_suppliers s on s.id=c.supplier_id
 join private.whatsapp_purchase_orders po on po.id=c.purchase_order_id
 join private.whatsapp_purchase_order_items i on i.id=c.purchase_order_item_id
 where c.shop_id=p_shop_id;
 return v_result;
end;
$function$;

revoke all on function public.whatsapp_open_variant_supplier_claim(text,text,text,text,bigint,text,uuid) from public,anon,authenticated;
grant execute on function public.whatsapp_open_variant_supplier_claim(text,text,text,text,bigint,text,uuid) to service_role;
revoke all on function public.whatsapp_open_supplier_claim(uuid,text,text,bigint,text,uuid,uuid) from public,anon,authenticated;
grant execute on function public.whatsapp_open_supplier_claim(uuid,text,text,bigint,text,uuid,uuid) to service_role;
revoke all on function public.whatsapp_receive_supplier_claim_replacement(uuid,text,text,bigint,bigint,text,uuid,uuid) from public,anon,authenticated;
grant execute on function public.whatsapp_receive_supplier_claim_replacement(uuid,text,text,bigint,bigint,text,uuid,uuid) to service_role;
revoke all on function public.whatsapp_return_supplier_claim_goods(uuid,text,bigint,text,uuid,uuid) from public,anon,authenticated;
grant execute on function public.whatsapp_return_supplier_claim_goods(uuid,text,bigint,text,uuid,uuid) to service_role;
