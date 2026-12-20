create or replace function private.seller_update_order_status_impl(p_order_id uuid, p_new_status text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_current_status text;
  v_payment_status text;
begin
  if auth.uid() is null then
    raise exception 'Authentication required';
  end if;

  if p_order_id is null
     or p_new_status is null
     or p_new_status not in ('confirmed', 'completed', 'cancelled') then
    raise exception 'Invalid order status';
  end if;

  select o.status, o.payment_status
    into v_current_status, v_payment_status
  from public.orders o
  inner join public.shops s on s.id = o.shop_id
  where o.id = p_order_id
    and s.owner_id = auth.uid()
  for update of o;

  if not found then
    raise exception 'Order not found or access denied';
  end if;

  if v_current_status = p_new_status then
    return true;
  end if;

  if not (
    (v_current_status = 'pending' and p_new_status in ('confirmed', 'cancelled'))
    or
    (v_current_status = 'confirmed' and p_new_status in ('completed', 'cancelled'))
  ) then
    raise exception 'Order status transition not allowed';
  end if;

  if p_new_status = 'completed'
     and v_payment_status is distinct from 'paid' then
    raise exception 'Order payment must be confirmed before completion';
  end if;

  update public.orders
  set status = p_new_status
  where id = p_order_id;

  return true;
end;
$$;

revoke all on function private.seller_update_order_status_impl(uuid, text)
  from public, anon, authenticated;
grant execute on function private.seller_update_order_status_impl(uuid, text)
  to authenticated;

create or replace function public.seller_update_order_status(p_order_id uuid, p_new_status text)
returns boolean
language sql
security invoker
set search_path = ''
as $$
  select private.seller_update_order_status_impl(p_order_id, p_new_status);
$$;

revoke all on function public.seller_update_order_status(uuid, text)
  from public, anon, authenticated;
grant execute on function public.seller_update_order_status(uuid, text)
  to authenticated;
