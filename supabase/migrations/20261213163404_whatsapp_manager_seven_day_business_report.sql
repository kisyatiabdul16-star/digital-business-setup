-- Seven-day WhatsApp business report, restricted to linked shop owners/managers.
create or replace function public.whatsapp_manager_business_report(p_sender_hash text)
returns jsonb
language plpgsql
security definer
set search_path=''
as $$
declare
 v_shop_id uuid;
 v_currency text;
 v_report jsonb;
begin
 if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$' then
  raise exception 'Invalid WhatsApp operator identity';
 end if;

 select s.id,s.currency into v_shop_id,v_currency
 from private.whatsapp_merchant_operators o
 join public.shops s on s.id=o.shop_id
 where o.sender_hash=p_sender_hash
   and o.status='active'
   and s.status='active'
   and o.operator_role in ('owner','manager')
 order by o.linked_at desc
 limit 1;

 if v_shop_id is null then
  raise exception 'Permission denied';
 end if;

 select jsonb_build_object(
  'currency',v_currency,
  'period_days',7,
  'orders_total',count(*),
  'orders_pending',count(*) filter(where o.status='pending'),
  'orders_confirmed',count(*) filter(where o.status='confirmed'),
  'orders_completed',count(*) filter(where o.status='completed'),
  'orders_cancelled',count(*) filter(where o.status='cancelled'),
  'sales_total',coalesce(sum(o.total_amount) filter(where o.status in ('confirmed','completed')),0),
  'paid_total',coalesce(sum(o.total_amount) filter(where o.payment_status='paid' and o.status<>'cancelled'),0),
  'unpaid_total',coalesce(sum(o.total_amount) filter(where o.payment_status<>'paid' and o.status<>'cancelled'),0)
 ) into v_report
 from public.orders o
 where o.shop_id=v_shop_id
   and o.created_at >= now() - interval '7 days';

 return v_report || jsonb_build_object(
  'credit_outstanding',
  coalesce((
   select sum(case when e.entry_type='charge' then e.amount else -e.amount end)
   from private.whatsapp_customer_credit_accounts a
   join private.whatsapp_customer_credit_entries e on e.account_id=a.id
   where a.shop_id=v_shop_id
  ),0)
 );
end;
$$;

revoke all on function public.whatsapp_manager_business_report(text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_business_report(text) to service_role;
