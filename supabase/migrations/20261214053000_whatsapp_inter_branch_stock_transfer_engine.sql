create table if not exists private.whatsapp_stock_transfers (
 id uuid primary key default gen_random_uuid(), shop_id uuid not null references public.shops(id) on delete cascade,
 transfer_reference text not null, request_id uuid not null, product_id uuid not null references public.products(id),
 product_name_snapshot text not null, source_location_id uuid not null references private.inventory_locations(id),
 destination_location_id uuid not null references private.inventory_locations(id), quantity bigint not null check(quantity between 1 and 1000000000),
 status text not null default 'requested' check(status in ('requested','dispatched','received','cancelled')),
 requested_by_sender_hash text not null, dispatched_by_sender_hash text, received_by_sender_hash text,
 dispatched_at timestamptz, received_at timestamptz, note text, created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(), unique(shop_id,transfer_reference),unique(shop_id,request_id),
 check(source_location_id<>destination_location_id)
);
create index if not exists whatsapp_stock_transfers_status_idx on private.whatsapp_stock_transfers(shop_id,status,created_at desc);
create table if not exists private.whatsapp_stock_transfer_events (
 id uuid primary key default gen_random_uuid(),shop_id uuid not null references public.shops(id) on delete cascade,
 transfer_id uuid not null references private.whatsapp_stock_transfers(id) on delete cascade,
 event_type text not null,actor_sender_hash text not null,actor_role text not null,note text,created_at timestamptz not null default now()
);
create index if not exists whatsapp_stock_transfer_events_transfer_idx on private.whatsapp_stock_transfer_events(shop_id,transfer_id,created_at desc);
alter table private.whatsapp_stock_transfers enable row level security;
alter table private.whatsapp_stock_transfer_events enable row level security;
revoke all on private.whatsapp_stock_transfers,private.whatsapp_stock_transfer_events from public,anon,authenticated;
create or replace function private.prevent_stock_transfer_event_mutation() returns trigger language plpgsql set search_path='' as $$
begin raise exception 'Stock transfer events are append-only'; end; $$;
drop trigger if exists whatsapp_stock_transfer_events_immutable on private.whatsapp_stock_transfer_events;
create trigger whatsapp_stock_transfer_events_immutable before update or delete on private.whatsapp_stock_transfer_events for each row execute function private.prevent_stock_transfer_event_mutation();

create or replace function public.whatsapp_create_stock_transfer(p_shop_id uuid,p_source_location text,p_destination_location text,p_product_name text,p_quantity bigint,p_sender_hash text,p_request_id uuid,p_note text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare v_role text; v_product_id uuid; v_product_name text; v_source uuid; v_dest uuid; v_ref text; v_id uuid; v_available bigint;
begin
 if p_shop_id is null or p_sender_hash !~ '^[0-9a-f]{64}$' or p_request_id is null or p_quantity not between 1 and 1000000000
 or length(btrim(p_product_name)) not between 1 and 150 or length(btrim(p_source_location)) not between 1 and 120
 or length(btrim(p_destination_location)) not between 1 and 120 or (p_note is not null and length(p_note)>500) then raise exception 'Invalid stock transfer request'; end if;
 select operator_role into v_role from private.whatsapp_merchant_operators where shop_id=p_shop_id and sender_hash=p_sender_hash and status='active' and revoked_at is null and operator_role in ('owner','manager') limit 1;
 if v_role is null then raise exception 'Active owner or manager required'; end if;
 select id,transfer_reference,status into v_id,v_ref,v_role from private.whatsapp_stock_transfers where shop_id=p_shop_id and request_id=p_request_id;
 if found then return jsonb_build_object('success',true,'duplicate',true,'transfer_id',v_id,'reference',v_ref,'status',v_role); end if;
 select id into v_source from private.inventory_locations where shop_id=p_shop_id and is_active and lower(btrim(name))=lower(btrim(p_source_location));
 select id into v_dest from private.inventory_locations where shop_id=p_shop_id and is_active and lower(btrim(name))=lower(btrim(p_destination_location));
 if v_source is null or v_dest is null then raise exception 'Active source and destination locations required'; end if;
 if v_source=v_dest then raise exception 'Source and destination must differ'; end if;
 select id,name into v_product_id,v_product_name from public.products where shop_id=p_shop_id and is_available and lower(btrim(name))=lower(btrim(p_product_name)) limit 1;
 if v_product_id is null then raise exception 'Available product not found'; end if;
 select greatest(coalesce(available,on_hand-reserved-blocked,0),0) into v_available from private.inventory_balances where shop_id=p_shop_id and location_id=v_source and product_id=v_product_id;
 if coalesce(v_available,0)<p_quantity then raise exception 'Insufficient available source stock'; end if;
 v_ref:='TR-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,10));
 insert into private.whatsapp_stock_transfers(shop_id,transfer_reference,request_id,product_id,product_name_snapshot,source_location_id,destination_location_id,quantity,requested_by_sender_hash,note)
 values(p_shop_id,v_ref,p_request_id,v_product_id,v_product_name,v_source,v_dest,p_quantity,p_sender_hash,nullif(btrim(p_note),'')) returning id into v_id;
 insert into private.whatsapp_stock_transfer_events(shop_id,transfer_id,event_type,actor_sender_hash,actor_role,note) values(p_shop_id,v_id,'requested',p_sender_hash,v_role,nullif(btrim(p_note),''));
 return jsonb_build_object('success',true,'transfer_id',v_id,'reference',v_ref,'status','requested','quantity',p_quantity,'product',v_product_name);
end; $$;

create or replace function public.whatsapp_dispatch_stock_transfer(p_shop_id uuid,p_transfer_reference text,p_sender_hash text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare v_t private.whatsapp_stock_transfers%rowtype; v_role text; v_user_id uuid; v_balance private.inventory_balances%rowtype; v_req uuid;
begin
 select operator_role,user_id into v_role,v_user_id from private.whatsapp_merchant_operators where shop_id=p_shop_id and sender_hash=p_sender_hash and status='active' and revoked_at is null and operator_role in ('owner','manager') limit 1;
 if v_role is null then raise exception 'Active owner or manager required'; end if;
 select * into v_t from private.whatsapp_stock_transfers where shop_id=p_shop_id and transfer_reference=upper(btrim(p_transfer_reference)) for update;
 if not found then raise exception 'Stock transfer not found'; end if;
 if v_t.status in ('dispatched','received') then return jsonb_build_object('success',true,'duplicate',true,'reference',v_t.transfer_reference,'status',v_t.status); end if;
 if v_t.status<>'requested' then raise exception 'Transfer is not awaiting dispatch'; end if;
 select * into v_balance from private.inventory_balances where shop_id=p_shop_id and location_id=v_t.source_location_id and product_id=v_t.product_id for update;
 if not found or coalesce(v_balance.available,v_balance.on_hand-v_balance.reserved-v_balance.blocked,0)<v_t.quantity then raise exception 'Source available stock changed; dispatch blocked'; end if;
 update private.inventory_balances set on_hand=on_hand-v_t.quantity,updated_at=now() where id=v_balance.id;
 v_req:=gen_random_uuid();
 insert into private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,request_id,actor_user_id,reference_type,reference_id,note)
 values(p_shop_id,v_t.source_location_id,v_t.product_id,'transfer_out',v_t.quantity,-v_t.quantity,v_req,v_user_id,'stock_transfer',v_t.id,'Dispatched to destination');
 update private.whatsapp_stock_transfers set status='dispatched',dispatched_by_sender_hash=p_sender_hash,dispatched_at=now(),updated_at=now() where id=v_t.id;
 insert into private.whatsapp_stock_transfer_events(shop_id,transfer_id,event_type,actor_sender_hash,actor_role,note) values(p_shop_id,v_t.id,'dispatched',p_sender_hash,v_role,'Stock deducted from source');
 return jsonb_build_object('success',true,'reference',v_t.transfer_reference,'status','dispatched','quantity',v_t.quantity);
end; $$;

create or replace function public.whatsapp_receive_stock_transfer(p_shop_id uuid,p_transfer_reference text,p_sender_hash text,p_request_id uuid,p_note text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare v_t private.whatsapp_stock_transfers%rowtype; v_role text; v_user_id uuid; v_balance private.inventory_balances%rowtype;
begin
 if p_request_id is null or (p_note is not null and length(p_note)>500) then raise exception 'Invalid receipt request'; end if;
 select operator_role,user_id into v_role,v_user_id from private.whatsapp_merchant_operators where shop_id=p_shop_id and sender_hash=p_sender_hash and status='active' and revoked_at is null and operator_role in ('owner','manager','staff') limit 1;
 if v_role is null then raise exception 'Active operator required'; end if;
 select * into v_t from private.whatsapp_stock_transfers where shop_id=p_shop_id and transfer_reference=upper(btrim(p_transfer_reference)) for update;
 if not found then raise exception 'Stock transfer not found'; end if;
 if v_t.status='received' then return jsonb_build_object('success',true,'duplicate',true,'reference',v_t.transfer_reference,'status','received'); end if;
 if v_t.status<>'dispatched' then raise exception 'Only dispatched transfers can be received'; end if;
 if v_role='staff' and not exists(select 1 from private.whatsapp_operator_location_access where shop_id=p_shop_id and sender_hash=p_sender_hash and location_id=v_t.destination_location_id) then raise exception 'Staff is not assigned to destination branch'; end if;
 insert into private.inventory_balances(shop_id,location_id,product_id,on_hand) values(p_shop_id,v_t.destination_location_id,v_t.product_id,0) on conflict(location_id,product_id) do nothing;
 select * into v_balance from private.inventory_balances where shop_id=p_shop_id and location_id=v_t.destination_location_id and product_id=v_t.product_id for update;
 update private.inventory_balances set on_hand=on_hand+v_t.quantity,updated_at=now() where id=v_balance.id;
 insert into private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,request_id,actor_user_id,reference_type,reference_id,note)
 values(p_shop_id,v_t.destination_location_id,v_t.product_id,'transfer_in',v_t.quantity,p_request_id,v_user_id,'stock_transfer',v_t.id,nullif(btrim(p_note),''));
 update private.whatsapp_stock_transfers set status='received',received_by_sender_hash=p_sender_hash,received_at=now(),updated_at=now() where id=v_t.id;
 insert into private.whatsapp_stock_transfer_events(shop_id,transfer_id,event_type,actor_sender_hash,actor_role,note) values(p_shop_id,v_t.id,'received',p_sender_hash,v_role,nullif(btrim(p_note),''));
 return jsonb_build_object('success',true,'reference',v_t.transfer_reference,'status','received','quantity',v_t.quantity,'product',v_t.product_name_snapshot);
end; $$;

revoke all on function public.whatsapp_create_stock_transfer(uuid,text,text,text,bigint,text,uuid,text) from public,anon,authenticated;
revoke all on function public.whatsapp_dispatch_stock_transfer(uuid,text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_receive_stock_transfer(uuid,text,text,uuid,text) from public,anon,authenticated;
grant execute on function public.whatsapp_create_stock_transfer(uuid,text,text,text,bigint,text,uuid,text) to service_role;
grant execute on function public.whatsapp_dispatch_stock_transfer(uuid,text,text) to service_role;
grant execute on function public.whatsapp_receive_stock_transfer(uuid,text,text,uuid,text) to service_role;