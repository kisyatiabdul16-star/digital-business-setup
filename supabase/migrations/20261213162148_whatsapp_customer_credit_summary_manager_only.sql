-- Restrict customer credit balances to shop owners and managers.
create or replace function public.whatsapp_customer_credit_summary(p_sender_hash text)
returns table(customer_name text,outstanding numeric,currency text,last_activity timestamptz)
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid;
begin
 select s.id into v_shop_id from private.whatsapp_merchant_operators o
 join public.shops s on s.id=o.shop_id
 where o.sender_hash=p_sender_hash and o.status='active' and s.status='active'
 and o.operator_role in ('owner','manager')
 order by o.linked_at desc limit 1;
 if v_shop_id is null then raise exception 'Permission denied'; end if;
 return query select a.customer_name,
 sum(case when e.entry_type='charge' then e.amount else -e.amount end),
 s.currency,max(e.created_at)
 from private.whatsapp_customer_credit_accounts a join public.shops s on s.id=a.shop_id
 join private.whatsapp_customer_credit_entries e on e.account_id=a.id
 where a.shop_id=v_shop_id group by a.id,a.customer_name,s.currency
 having sum(case when e.entry_type='charge' then e.amount else -e.amount end)>0
 order by max(e.created_at) desc limit 30;
end; $$;
revoke all on function public.whatsapp_customer_credit_summary(text) from public,anon,authenticated;
grant execute on function public.whatsapp_customer_credit_summary(text) to service_role;