-- Let a customer read only the credit account tied to their own WhatsApp sender
-- and the specific merchant number they contacted.
create or replace function public.whatsapp_customer_credit_statement(
 p_phone_number_id text,
 p_customer_phone_hash text
)
returns jsonb
language plpgsql
security definer
set search_path=''
as $$
declare
 v_shop_id uuid;
 v_statement jsonb;
begin
 if p_phone_number_id is null or length(p_phone_number_id) not between 5 and 40
 or p_customer_phone_hash is null or p_customer_phone_hash !~ '^[0-9a-f]{64}$' then
  raise exception 'Invalid customer credit statement request';
 end if;

 select c.shop_id into v_shop_id
 from private.whatsapp_shop_connections c
 join public.shops s on s.id=c.shop_id
 where c.phone_number_id=p_phone_number_id
   and c.connection_status='active'
   and s.status='active'
 limit 1;

 if v_shop_id is null then
  raise exception 'WhatsApp shop connection not active';
 end if;

 select jsonb_build_object(
   'found',true,
   'customer_name',a.customer_name,
   'currency',s.currency,
   'outstanding',coalesce(sum(case when e.entry_type='charge' then e.amount else -e.amount end),0),
   'entries',coalesce(
     (select jsonb_agg(x.entry_json order by x.created_at desc)
      from (
        select jsonb_build_object('entry_type',recent.entry_type,'amount',recent.amount,'created_at',recent.created_at) as entry_json,
               recent.created_at
        from private.whatsapp_customer_credit_entries recent
        where recent.account_id=a.id
        order by recent.created_at desc
        limit 8
      ) x),
     '[]'::jsonb
   )
 ) into v_statement
 from private.whatsapp_customer_credit_accounts a
 join public.shops s on s.id=a.shop_id
 join private.whatsapp_customer_credit_entries e on e.account_id=a.id
 where a.shop_id=v_shop_id and a.customer_phone_hash=p_customer_phone_hash
 group by a.id,a.customer_name,s.currency;

 return coalesce(v_statement,jsonb_build_object('found',false));
end;
$$;

revoke all on function public.whatsapp_customer_credit_statement(text,text) from public,anon,authenticated;
grant execute on function public.whatsapp_customer_credit_statement(text,text) to service_role;