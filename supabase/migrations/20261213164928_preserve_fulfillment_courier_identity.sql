-- Preserve the courier identity when later delivery-stage confirmations do not include a new courier.
create or replace function private.sync_fulfillment_courier_identity()
returns trigger language plpgsql security definer set search_path=''
as $$
begin
 if new.action_type='update_fulfillment' and new.status='executed' and old.status is distinct from new.status then
  update private.whatsapp_order_fulfillments f
  set courier_sender_hash=coalesce(nullif(new.action_payload->>'courier_sender_hash',''),f.courier_sender_hash)
  where f.shop_id=new.shop_id and f.order_id=(new.action_payload->>'order_id')::uuid;
 end if;
 return new;
end; $$;
revoke all on function private.sync_fulfillment_courier_identity() from public,anon,authenticated,service_role;
