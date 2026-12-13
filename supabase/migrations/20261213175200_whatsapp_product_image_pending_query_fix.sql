create or replace function public.whatsapp_manager_pending_product_image(p_sender_hash text)
returns table(session_id uuid,shop_id uuid,product_id uuid,product_name text,expires_at timestamptz)
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_role text;
begin
 select c.shop_id,c.operator_role into v_shop_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 update private.whatsapp_product_image_sessions s set status='expired'
 where s.sender_hash=p_sender_hash and s.status='waiting' and s.expires_at<=now();
 return query
 select s.id,s.shop_id,s.product_id,p.name,s.expires_at
 from private.whatsapp_product_image_sessions s
 join public.products p on p.id=s.product_id and p.shop_id=s.shop_id
 where s.sender_hash=p_sender_hash and s.shop_id=v_shop_id
  and s.status='waiting' and s.expires_at>now()
 order by s.created_at desc limit 1;
end; $$;
revoke all on function public.whatsapp_manager_pending_product_image(text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_pending_product_image(text) to service_role;
