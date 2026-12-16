
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='private.product_variants'::regclass
      and conname='product_variants_shop_product_id_id_key'
  ) then
    alter table private.product_variants
      add constraint product_variants_shop_product_id_id_key unique (shop_id,product_id,id);
  end if;
end $$;

create table if not exists private.inventory_variant_balances (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  location_id uuid not null,
  product_id uuid not null,
  variant_id uuid not null,
  on_hand bigint not null default 0 check (on_hand >= 0),
  reserved bigint not null default 0 check (reserved >= 0 and reserved <= on_hand),
  blocked bigint not null default 0 check (blocked >= 0 and blocked <= (on_hand - reserved)),
  available bigint generated always as (on_hand - reserved - blocked) stored,
  updated_at timestamptz not null default now(),
  constraint inventory_variant_balances_location_fk
    foreign key (shop_id,location_id)
    references private.inventory_locations(shop_id,id) on delete restrict,
  constraint inventory_variant_balances_variant_fk
    foreign key (shop_id,product_id,variant_id)
    references private.product_variants(shop_id,product_id,id) on delete restrict,
  constraint inventory_variant_balances_location_variant_key
    unique (shop_id,location_id,variant_id)
);

alter table private.inventory_movements add column if not exists variant_id uuid;
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='private.inventory_movements'::regclass
      and conname='inventory_movements_variant_fk'
  ) then
    alter table private.inventory_movements
      add constraint inventory_movements_variant_fk
      foreign key (shop_id,product_id,variant_id)
      references private.product_variants(shop_id,product_id,id) on delete restrict;
  end if;
end $$;

create index if not exists inventory_variant_balances_available_idx
  on private.inventory_variant_balances(shop_id,product_id,variant_id,location_id)
  where available > 0;
create index if not exists inventory_movements_order_variant_idx
  on private.inventory_movements(shop_id,reference_id,product_id,variant_id,location_id)
  where reference_type='order';

alter table private.inventory_variant_balances enable row level security;
revoke all on private.inventory_variant_balances from public,anon,authenticated;
grant select,insert,update,delete on private.inventory_variant_balances to service_role;

CREATE OR REPLACE FUNCTION private.queue_whatsapp_variant_inventory_catalog_change()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$;
declare v_shop_id uuid; v_product_id uuid;
begin
  if tg_op='DELETE' then
    v_shop_id:=old.shop_id; v_product_id:=old.product_id;
  else
    v_shop_id:=new.shop_id; v_product_id:=new.product_id;
  end if;
  perform private.queue_whatsapp_catalog_product(v_shop_id,v_product_id);
  return null;
end;
$function$;

drop trigger if exists inventory_variant_balances_whatsapp_catalog_queue on private.inventory_variant_balances;
create trigger inventory_variant_balances_whatsapp_catalog_queue
after insert or update or delete on private.inventory_variant_balances
for each row execute function private.queue_whatsapp_variant_inventory_catalog_change();

CREATE OR REPLACE FUNCTION private.reserve_inventory_for_order_item()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$;
declare
  v_shop_id uuid; v_status text; v_tracking boolean;
  v_balance record; v_remaining bigint; v_take bigint;
begin
  if new.product_id is null then return new; end if;
  select o.shop_id,o.status into v_shop_id,v_status
  from public.orders o where o.id=new.order_id;
  if not found or v_status<>'pending' then return new; end if;

  select ps.tracking_enabled into v_tracking
  from private.inventory_product_settings ps
  where ps.shop_id=v_shop_id and ps.product_id=new.product_id;
  if coalesce(v_tracking,false)=false then return new; end if;

  v_remaining:=new.quantity::bigint;
  if new.variant_id is not null then
    for v_balance in
      select b.* from private.inventory_variant_balances b
      join private.inventory_locations l on l.id=b.location_id and l.shop_id=b.shop_id
      where b.shop_id=v_shop_id and b.product_id=new.product_id
        and b.variant_id=new.variant_id and l.is_active=true
      order by l.priority,l.created_at,b.location_id for update of b
    loop
      exit when v_remaining=0;
      if v_balance.available<=0 then continue; end if;
      v_take:=least(v_remaining,v_balance.available);
      update private.inventory_variant_balances set reserved=reserved+v_take,updated_at=now() where id=v_balance.id;
      insert into private.inventory_movements(shop_id,location_id,product_id,variant_id,movement_type,quantity,delta_reserved,reference_type,reference_id,request_id,note)
      values(v_shop_id,v_balance.location_id,new.product_id,new.variant_id,'reserve',v_take,v_take,'order',new.order_id,gen_random_uuid(),'Automatic variant reservation across active inventory locations');
      v_remaining:=v_remaining-v_take;
    end loop;
  else
    for v_balance in
      select b.* from private.inventory_balances b
      join private.inventory_locations l on l.id=b.location_id and l.shop_id=b.shop_id
      where b.shop_id=v_shop_id and b.product_id=new.product_id and l.is_active=true
      order by l.priority,l.created_at,b.location_id for update of b
    loop
      exit when v_remaining=0;
      if v_balance.available<=0 then continue; end if;
      v_take:=least(v_remaining,v_balance.available);
      update private.inventory_balances set reserved=reserved+v_take,updated_at=now() where id=v_balance.id;
      insert into private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_reserved,reference_type,reference_id,request_id,note)
      values(v_shop_id,v_balance.location_id,new.product_id,'reserve',v_take,v_take,'order',new.order_id,gen_random_uuid(),'Automatic order reservation across active inventory locations');
      v_remaining:=v_remaining-v_take;
    end loop;
  end if;

  if v_remaining>0 then
    raise exception 'Insufficient inventory for product %, variant %, remaining %',new.product_id,new.variant_id,v_remaining;
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.finalize_order_inventory_reservation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$;
declare
  v_item record;
  v_balance record;
  v_kind text;
  v_on_hand_delta bigint;
begin
  if old.status is not distinct from new.status then return new; end if;
  if new.status not in ('cancelled','completed') then return new; end if;

  for v_item in
    select m.shop_id,m.location_id,m.product_id,m.variant_id,
           sum(m.delta_reserved)::bigint as outstanding_reserved
    from private.inventory_movements m
    where m.reference_type='order' and m.reference_id=new.id
      and m.shop_id=new.shop_id
      and m.movement_type in ('reserve','release','sale_commit')
    group by m.shop_id,m.location_id,m.product_id,m.variant_id
    having sum(m.delta_reserved)>0
    order by m.location_id,m.product_id,m.variant_id nulls first
  loop
    if v_item.variant_id is not null then
      select b.* into v_balance
      from private.inventory_variant_balances b
      where b.shop_id=v_item.shop_id and b.location_id=v_item.location_id
        and b.product_id=v_item.product_id and b.variant_id=v_item.variant_id
      for update;
    else
      select b.* into v_balance
      from private.inventory_balances b
      where b.shop_id=v_item.shop_id and b.location_id=v_item.location_id
        and b.product_id=v_item.product_id
      for update;
    end if;

    if not found then raise exception 'Reserved inventory balance missing for order %',new.id; end if;
    if v_balance.reserved<v_item.outstanding_reserved
       or v_balance.on_hand<v_item.outstanding_reserved then
      raise exception 'Reserved inventory is inconsistent for order %',new.id;
    end if;

    if new.status='cancelled' then
      v_kind:='release'; v_on_hand_delta:=0;
    else
      v_kind:='sale_commit'; v_on_hand_delta:=-v_item.outstanding_reserved;
    end if;

    if v_item.variant_id is not null then
      update private.inventory_variant_balances
      set reserved=reserved-v_item.outstanding_reserved,
          on_hand=on_hand+v_on_hand_delta,updated_at=now()
      where id=v_balance.id;
    else
      update private.inventory_balances
      set reserved=reserved-v_item.outstanding_reserved,
          on_hand=on_hand+v_on_hand_delta,updated_at=now()
      where id=v_balance.id;
    end if;

    insert into private.inventory_movements(
      shop_id,location_id,product_id,variant_id,movement_type,quantity,
      delta_on_hand,delta_reserved,reference_type,reference_id,request_id,note
    ) values (
      v_item.shop_id,v_item.location_id,v_item.product_id,v_item.variant_id,
      v_kind,v_item.outstanding_reserved,v_on_hand_delta,
      -v_item.outstanding_reserved,'order',new.id,gen_random_uuid(),
      case when new.status='cancelled'
        then 'Outstanding order reservation released after cancellation'
        else 'Outstanding order reservation committed after completion'
      end
    );
  end loop;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION private.whatsapp_inventory_update_variant_stock_at_location(p_sender_hash text, p_product_name text, p_variant_name text, p_location_name text, p_action text, p_quantity bigint, p_request_id uuid, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$;
declare
  v_shop_id uuid; v_user_id uuid; v_role text;
  v_product_id uuid; v_product_label text; v_product_matches integer;
  v_variant_id uuid; v_variant_label text; v_variant_matches integer;
  v_location_id uuid; v_location_label text; v_location_matches integer;
  v_old_on_hand bigint; v_reserved bigint; v_blocked bigint;
  v_new_on_hand bigint; v_delta bigint; v_movement_type text;
begin
  if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
    or p_product_name is null or char_length(btrim(p_product_name)) not between 1 and 150
    or p_variant_name is null or char_length(btrim(p_variant_name)) not between 1 and 150
    or p_location_name is null or char_length(btrim(p_location_name)) not between 2 and 100
    or p_action is null or p_action not in ('set','add','subtract')
    or p_quantity is null or p_quantity<0 or p_quantity>1000000000
    or (p_action<>'set' and p_quantity<1)
    or p_request_id is null or (p_note is not null and char_length(p_note)>500) then
    raise exception 'Invalid variant stock request';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_request_id::text,0));

  select c.shop_id,c.user_id,c.operator_role
  into v_shop_id,v_user_id,v_role
  from public.whatsapp_manager_context(p_sender_hash) c;
  if not found or v_role not in ('owner','manager','staff') then
    raise exception 'Permission denied';
  end if;

  if exists(select 1 from private.inventory_movements m
    where m.shop_id=v_shop_id and m.request_id=p_request_id) then
    return jsonb_build_object('success',true,'duplicate',true);
  end if;

  select count(*)::integer into v_location_matches
  from private.inventory_locations l
  where l.shop_id=v_shop_id and l.is_active=true
    and lower(btrim(l.name))=lower(btrim(p_location_name));
  if v_location_matches=0 then raise exception 'Active inventory location not found'; end if;
  if v_location_matches>1 then raise exception 'Inventory location name is ambiguous'; end if;

  select l.id,l.name into v_location_id,v_location_label
  from private.inventory_locations l
  where l.shop_id=v_shop_id and l.is_active=true
    and lower(btrim(l.name))=lower(btrim(p_location_name))
  for share;

  if v_role='staff' and not exists(
    select 1 from private.whatsapp_operator_location_access a
    where a.shop_id=v_shop_id and a.sender_hash=p_sender_hash
      and a.location_id=v_location_id
  ) then raise exception 'Staff operator is not assigned to this location'; end if;

  select count(*)::integer into v_product_matches
  from public.products p
  where p.shop_id=v_shop_id and lower(btrim(p.name))=lower(btrim(p_product_name));
  if v_product_matches=0 then raise exception 'Product not found'; end if;
  if v_product_matches>1 then raise exception 'Product name is ambiguous'; end if;

  select p.id,p.name into v_product_id,v_product_label
  from public.products p
  where p.shop_id=v_shop_id and lower(btrim(p.name))=lower(btrim(p_product_name))
  for update;

  select count(*)::integer into v_variant_matches
  from private.product_variants v
  where v.shop_id=v_shop_id and v.product_id=v_product_id
    and v.is_active=true and lower(btrim(v.name))=lower(btrim(p_variant_name));
  if v_variant_matches=0 then raise exception 'Active product variant not found'; end if;
  if v_variant_matches>1 then raise exception 'Variant name is ambiguous'; end if;

  select v.id,v.name into v_variant_id,v_variant_label
  from private.product_variants v
  where v.shop_id=v_shop_id and v.product_id=v_product_id
    and v.is_active=true and lower(btrim(v.name))=lower(btrim(p_variant_name))
  for update;

  insert into private.inventory_product_settings(shop_id,product_id,tracking_enabled)
  values(v_shop_id,v_product_id,true)
  on conflict(shop_id,product_id)
  do update set tracking_enabled=true,updated_at=now();

  insert into private.inventory_variant_balances(shop_id,location_id,product_id,variant_id,on_hand)
  values(v_shop_id,v_location_id,v_product_id,v_variant_id,0)
  on conflict(shop_id,location_id,variant_id) do nothing;

  select b.on_hand,b.reserved,b.blocked
  into v_old_on_hand,v_reserved,v_blocked
  from private.inventory_variant_balances b
  where b.shop_id=v_shop_id and b.location_id=v_location_id
    and b.product_id=v_product_id and b.variant_id=v_variant_id
  for update;

  if p_action='set' then
    v_new_on_hand:=p_quantity; v_delta:=v_new_on_hand-v_old_on_hand;
  elsif p_action='add' then
    v_delta:=p_quantity; v_new_on_hand:=v_old_on_hand+v_delta;
  else
    v_delta:=-p_quantity; v_new_on_hand:=v_old_on_hand+v_delta;
  end if;

  if v_new_on_hand<v_reserved+v_blocked or v_new_on_hand<0 then
    raise exception 'Stock cannot be reduced below reserved and blocked quantity';
  end if;

  if v_delta=0 then
    return jsonb_build_object('success',true,'unchanged',true,
      'product_id',v_product_id,'product_name',v_product_label,
      'variant_id',v_variant_id,'variant_name',v_variant_label,
      'location',v_location_label,'on_hand',v_new_on_hand,
      'reserved',v_reserved,'blocked',v_blocked,
      'available',v_new_on_hand-v_reserved-v_blocked);
  end if;

  update private.inventory_variant_balances
  set on_hand=v_new_on_hand,updated_at=now()
  where shop_id=v_shop_id and location_id=v_location_id
    and product_id=v_product_id and variant_id=v_variant_id;

  v_movement_type:=case
    when p_action='set' and v_old_on_hand=0 and v_delta>0 then 'opening'
    when p_action='set' and v_delta>0 then 'receive'
    when p_action='set' and v_delta<0 then 'adjustment_out'
    when v_delta>0 then 'adjustment_in'
    else 'adjustment_out' end;

  insert into private.inventory_movements(
    shop_id,location_id,product_id,variant_id,movement_type,quantity,
    delta_on_hand,request_id,actor_user_id,note
  ) values (
    v_shop_id,v_location_id,v_product_id,v_variant_id,v_movement_type,
    abs(v_delta),v_delta,p_request_id,v_user_id,
    coalesce(nullif(btrim(p_note),''),'WhatsApp variant stock update at '||v_location_label)
  );

  return jsonb_build_object('success',true,
    'product_id',v_product_id,'product_name',v_product_label,
    'variant_id',v_variant_id,'variant_name',v_variant_label,
    'location_id',v_location_id,'location',v_location_label,
    'on_hand',v_new_on_hand,'reserved',v_reserved,'blocked',v_blocked,
    'available',v_new_on_hand-v_reserved-v_blocked);
end;
$function$;

revoke all on function private.whatsapp_inventory_update_variant_stock_at_location(text,text,text,text,text,bigint,uuid,text) from public,anon,authenticated;
grant execute on function private.whatsapp_inventory_update_variant_stock_at_location(text,text,text,text,text,bigint,uuid,text) to service_role;

CREATE OR REPLACE FUNCTION private.whatsapp_inventory_variant_products(p_sender_hash text, p_location_name text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$;
declare
  v_shop_id uuid; v_role text; v_location_id uuid;
  v_location_matches integer; v_rows jsonb;
begin
  if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or (p_location_name is not null and char_length(btrim(p_location_name)) not between 2 and 100) then
    raise exception 'Invalid variant stock query';
  end if;

  select c.shop_id,c.operator_role into v_shop_id,v_role
  from public.whatsapp_manager_context(p_sender_hash) c;
  if not found or v_role not in ('owner','manager','staff') then
    raise exception 'Permission denied';
  end if;

  if p_location_name is not null then
    select count(*)::integer into v_location_matches
    from private.inventory_locations l
    where l.shop_id=v_shop_id and l.is_active=true
      and lower(btrim(l.name))=lower(btrim(p_location_name));
    if v_location_matches=0 then raise exception 'Active inventory location not found'; end if;
    if v_location_matches>1 then raise exception 'Inventory location name is ambiguous'; end if;
    select l.id into v_location_id
    from private.inventory_locations l
    where l.shop_id=v_shop_id and l.is_active=true
      and lower(btrim(l.name))=lower(btrim(p_location_name));
  end if;

  if v_role='staff' and p_location_name is not null and not exists(
    select 1 from private.whatsapp_operator_location_access a
    where a.shop_id=v_shop_id and a.sender_hash=p_sender_hash
      and a.location_id=v_location_id
  ) then raise exception 'Staff operator is not assigned to this location'; end if;

  select coalesce(jsonb_agg(x.row_data order by x.product_name,x.variant_name),'[]'::jsonb)
  into v_rows
  from (
    select
      p.name as product_name,
      v.name as variant_name,
      jsonb_build_object(
        'product_name',p.name,
        'variant_name',v.name,
        'attributes',v.attributes,
        'on_hand',coalesce(sum(b.on_hand),0),
        'reserved',coalesce(sum(b.reserved),0),
        'blocked',coalesce(sum(b.blocked),0),
        'available',coalesce(sum(b.available),0),
        'low_stock',coalesce(sum(b.available),0)<=coalesce(ps.low_stock_threshold,0),
        'locations',count(distinct l.id)
      ) as row_data
    from private.product_variants v
    join public.products p on p.id=v.product_id and p.shop_id=v.shop_id
    join private.inventory_product_settings ps
      on ps.shop_id=v.shop_id and ps.product_id=v.product_id and ps.tracking_enabled=true
    join private.inventory_locations l
      on l.shop_id=v.shop_id and l.is_active=true
      and (p_location_name is null or l.id=v_location_id)
      and (v_role<>'staff' or exists(
        select 1 from private.whatsapp_operator_location_access a
        where a.shop_id=v_shop_id and a.sender_hash=p_sender_hash and a.location_id=l.id
      ))
    left join private.inventory_variant_balances b
      on b.shop_id=v.shop_id and b.location_id=l.id
      and b.product_id=v.product_id and b.variant_id=v.id
    where v.shop_id=v_shop_id and v.is_active=true
    group by p.name,v.name,v.attributes,ps.low_stock_threshold
  ) x;

  return v_rows;
end;
$function$;

revoke all on function private.whatsapp_inventory_variant_products(text,text) from public,anon,authenticated;
grant execute on function private.whatsapp_inventory_variant_products(text,text) to service_role;
