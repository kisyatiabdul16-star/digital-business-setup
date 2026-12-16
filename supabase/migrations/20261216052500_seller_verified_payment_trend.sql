create or replace function public.seller_verified_payment_trend(p_shop_id uuid)
returns table (
  payment_day date,
  currency text,
  verified_amount numeric,
  verified_payments bigint
)
language plpgsql
stable
security definer
set search_path = ''
as $function$
begin
  if auth.uid() is null then
    raise exception 'Authentication required';
  end if;

  if not exists (
    select 1
    from public.shops s
    where s.id = p_shop_id
      and s.owner_id = auth.uid()
      and s.status = 'active'
  ) then
    raise exception 'Active shop owner access required';
  end if;

  return query
  select
    (i.verified_at at time zone 'Africa/Dar_es_Salaam')::date as payment_day,
    i.currency,
    sum(i.amount)::numeric as verified_amount,
    count(*)::bigint as verified_payments
  from private.order_payment_intents i
  join public.orders o
    on o.id = i.order_id
   and o.shop_id = i.shop_id
  where i.shop_id = p_shop_id
    and i.status = 'verified'
    and i.verified_at is not null
    and i.verified_at >= now() - interval '30 days'
    and o.payment_status = 'paid'
  group by 1, 2
  order by 1 asc, 2 asc;
end;
$function$;

revoke all on function public.seller_verified_payment_trend(uuid) from public;
revoke all on function public.seller_verified_payment_trend(uuid) from anon;
grant execute on function public.seller_verified_payment_trend(uuid) to authenticated;
