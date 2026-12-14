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
 values(p_shop_id,v_t.destination_location_id,v_t.product_id,'transfer_in',v_t.quantity,v_t.quantity,p_request_id,v_user_id,'stock_transfer',v_t.id,nullif(btrim(p_note),''));
 update private.whatsapp_stock_transfers set status='received',received_by_sender_hash=p_sender_hash,received_at=now(),updated_at=now() where id=v_t.id;
 insert into private.whatsapp_stock_transfer_events(shop_id,transfer_id,event_type,actor_sender_hash,actor_role,note) values(p_shop_id,v_t.id,'received',p_sender_hash,v_role,nullif(btrim(p_note),''));
 return jsonb_build_object('success',true,'reference',v_t.transfer_reference,'status','received','quantity',v_t.quantity,'product',v_t.product_name_snapshot);
end; $$;
revoke all on function public.whatsapp_receive_stock_transfer(uuid,text,text,uuid,text) from public,anon,authenticated;
grant execute on function public.whatsapp_receive_stock_transfer(uuid,text,text,uuid,text) to service_role;