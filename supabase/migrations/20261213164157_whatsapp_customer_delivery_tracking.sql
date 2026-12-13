-- Secure customer delivery tracking, scoped to the active shop and sender phone.
revoke all on function private.reject_fulfillment_event_mutation() from public,anon,authenticated,service_role;

create or replace function public.whatsapp_customer_delivery_tracking(
 p_phone_number_id text,p_customer_phone text
) returns table(order_reference text,order_status text,delivery_status text,courier_name text,delivery_updated_at timestamptz,total_amount numeric,currency text)
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_phone text;
begin
 if p_phone_number_id is null or char_length(p_phone_number_id) not between 5 and 40 or p_customer_phone is null then
  raise exception 'Invalid WhatsApp customer lookup';
 end if;
 v_phone:=pg_catalog.regexp_replace(p_customer_phone,'[^0-9]','','g');
 if v_phone !~ '^[0-9]{8,15}$' then raise exception 'Invalid WhatsApp customer lookup'; end if;
 select c.shop_id into v_shop_id from private.whatsapp_shop_connections c
 where c.phone_number_id=p_phone_number_id and c.connection_status='active' limit 1;
 if v_shop_id is null then return; end if;
 return query
 select o.order_reference,o.status,coalesce(f.delivery_status,'not_started'),f.courier_name,f.updated_at,o.total_amount,o.currency
 from public.orders o
 left join private.whatsapp_order_fulfillments f on f.shop_id=o.shop_id and f.order_id=o.id
 where o.shop_id=v_shop_id and pg_catalog.regexp_replace(o.customer_phone,'[^0-9]','','g')=v_phone
 order by o.created_at desc limit 5;
end; $$;
revoke all on function public.whatsapp_customer_delivery_tracking(text,text) from public,anon,authenticated;
grant execute on function public.whatsapp_customer_delivery_tracking(text,text) to service_role;
