-- WhatsApp customer credit ledger: shop-scoped accounts and append-only entries.
create table private.whatsapp_customer_credit_accounts (
 id uuid primary key default gen_random_uuid(),
 shop_id uuid not null references public.shops(id) on delete restrict,
 customer_phone_hash text not null check(customer_phone_hash ~ '^[0-9a-f]{64}$'),
 customer_name text not null check(char_length(btrim(customer_name)) between 2 and 100),
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 unique(shop_id,customer_phone_hash), unique(id,shop_id)
);
create table private.whatsapp_customer_credit_entries (
 id uuid primary key default gen_random_uuid(),
 shop_id uuid not null references public.shops(id) on delete restrict,
 account_id uuid not null,
 entry_type text not null check(entry_type in ('charge','cash_payment')),
 amount numeric(14,2) not null check(amount>0),
 currency text not null check(currency in ('TZS','USD')),
 source_order_id uuid references public.orders(id) on delete restrict,
 request_id uuid not null,
 note text,
 recorded_by_user_id uuid not null references auth.users(id) on delete restrict,
 created_at timestamptz not null default now(),
 constraint whatsapp_customer_credit_account_shop_fk foreign key(account_id,shop_id)
  references private.whatsapp_customer_credit_accounts(id,shop_id) on delete restrict,
 constraint whatsapp_customer_credit_request_unique unique(shop_id,request_id)
);
create unique index whatsapp_customer_credit_one_charge_per_order
 on private.whatsapp_customer_credit_entries(source_order_id)
 where entry_type='charge' and source_order_id is not null;
create index whatsapp_customer_credit_entries_account_created_idx
 on private.whatsapp_customer_credit_entries(account_id,created_at desc);
create index whatsapp_customer_credit_accounts_shop_updated_idx
 on private.whatsapp_customer_credit_accounts(shop_id,updated_at desc);
alter table private.whatsapp_customer_credit_accounts enable row level security;
alter table private.whatsapp_customer_credit_entries enable row level security;
revoke all on private.whatsapp_customer_credit_accounts from public,anon,authenticated,service_role;
revoke all on private.whatsapp_customer_credit_entries from public,anon,authenticated,service_role;
create or replace function private.reject_customer_credit_entry_mutation()
returns trigger language plpgsql set search_path=''
as $$ begin raise exception 'Customer credit ledger is append-only'; end; $$;
create trigger whatsapp_customer_credit_entries_no_update before update or delete
 on private.whatsapp_customer_credit_entries for each row execute function private.reject_customer_credit_entry_mutation();
create trigger whatsapp_customer_credit_entries_no_truncate before truncate
 on private.whatsapp_customer_credit_entries for each statement execute function private.reject_customer_credit_entry_mutation();

create or replace function public.whatsapp_customer_credit_add(
 p_sender_hash text,p_customer_phone_hash text,p_customer_phone text,p_customer_name text,
 p_order_reference text,p_amount numeric,p_request_id uuid,p_note text default null)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_user_id uuid; v_currency text; v_account_id uuid;
 v_order public.orders%rowtype; v_phone text; v_balance numeric(14,2);
begin
 if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
 or p_customer_phone_hash is null or p_customer_phone_hash !~ '^[0-9a-f]{64}$'
 or p_request_id is null or p_amount is null or p_amount<=0 or p_amount>999999999999.99
 then raise exception 'Invalid credit request'; end if;
 v_phone:=regexp_replace(coalesce(p_customer_phone,''),'[^0-9]','','g');
 if length(v_phone)<8 or length(v_phone)>15 or p_customer_name is null
 or char_length(btrim(p_customer_name)) not between 2 and 100
 or p_order_reference is null or char_length(btrim(p_order_reference)) not between 3 and 80
 then raise exception 'Invalid customer or order details'; end if;
 select s.id,o.user_id,s.currency into v_shop_id,v_user_id,v_currency
 from private.whatsapp_merchant_operators o join public.shops s on s.id=o.shop_id
 where o.sender_hash=p_sender_hash and o.status='active' and s.status='active'
 and o.operator_role in ('owner','manager') order by o.linked_at desc limit 1;
 if v_shop_id is null then raise exception 'Permission denied'; end if;
 select * into v_order from public.orders where shop_id=v_shop_id
 and order_reference=btrim(p_order_reference) for update;
 if not found then raise exception 'Order not found'; end if;
 if regexp_replace(v_order.customer_phone,'[^0-9]','','g')<>v_phone
 then raise exception 'Customer phone does not match order'; end if;
 if v_order.status='cancelled' then raise exception 'Cancelled order cannot become credit'; end if;
 if v_order.payment_status='paid' then raise exception 'Paid order cannot become credit'; end if;
 if p_amount>v_order.total_amount then raise exception 'Credit exceeds order total'; end if;
 insert into private.whatsapp_customer_credit_accounts(shop_id,customer_phone_hash,customer_name)
 values(v_shop_id,p_customer_phone_hash,btrim(p_customer_name))
 on conflict(shop_id,customer_phone_hash) do update set customer_name=excluded.customer_name,updated_at=now()
 returning id into v_account_id;
 if exists(select 1 from private.whatsapp_customer_credit_entries
  where source_order_id=v_order.id and entry_type='charge') then
  select coalesce(sum(case when entry_type='charge' then amount else -amount end),0)
   into v_balance from private.whatsapp_customer_credit_entries where account_id=v_account_id;
  return jsonb_build_object('duplicate',true,'customer_name',btrim(p_customer_name),'balance',v_balance,'currency',v_currency);
 end if;
 insert into private.whatsapp_customer_credit_entries(shop_id,account_id,entry_type,amount,currency,
 source_order_id,request_id,note,recorded_by_user_id)
 values(v_shop_id,v_account_id,'charge',p_amount,v_currency,v_order.id,p_request_id,
 nullif(left(btrim(coalesce(p_note,'')),300),''),v_user_id)
 on conflict(shop_id,request_id) do nothing;
 if not found then return jsonb_build_object('duplicate',true,'customer_name',btrim(p_customer_name)); end if;
 select coalesce(sum(case when entry_type='charge' then amount else -amount end),0)
 into v_balance from private.whatsapp_customer_credit_entries where account_id=v_account_id;
 update private.whatsapp_customer_credit_accounts set updated_at=now() where id=v_account_id;
 return jsonb_build_object('duplicate',false,'customer_name',btrim(p_customer_name),
 'balance',v_balance,'currency',v_currency,'order_reference',v_order.order_reference);
end; $$;

create or replace function public.whatsapp_customer_credit_cash_payment(
 p_sender_hash text,p_customer_phone_hash text,p_amount numeric,p_request_id uuid,p_note text default null)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_user_id uuid; v_account_id uuid; v_currency text; v_balance numeric(14,2);
begin
 if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
 or p_customer_phone_hash is null or p_customer_phone_hash !~ '^[0-9a-f]{64}$'
 or p_request_id is null or p_amount is null or p_amount<=0 then
 raise exception 'Invalid cash payment request'; end if;
 select s.id,o.user_id,s.currency into v_shop_id,v_user_id,v_currency
 from private.whatsapp_merchant_operators o join public.shops s on s.id=o.shop_id
 where o.sender_hash=p_sender_hash and o.status='active' and s.status='active'
 and o.operator_role in ('owner','manager') order by o.linked_at desc limit 1;
 if v_shop_id is null then raise exception 'Permission denied'; end if;
 select id into v_account_id from private.whatsapp_customer_credit_accounts
 where shop_id=v_shop_id and customer_phone_hash=p_customer_phone_hash for update;
 if v_account_id is null then raise exception 'Customer credit account not found'; end if;
 select coalesce(sum(case when entry_type='charge' then amount else -amount end),0)
 into v_balance from private.whatsapp_customer_credit_entries where account_id=v_account_id;
 if p_amount>v_balance then raise exception 'Payment exceeds outstanding balance'; end if;
 insert into private.whatsapp_customer_credit_entries(shop_id,account_id,entry_type,amount,currency,
 request_id,note,recorded_by_user_id)
 values(v_shop_id,v_account_id,'cash_payment',p_amount,v_currency,p_request_id,
 nullif(left(btrim(coalesce(p_note,'')),300),''),v_user_id)
 on conflict(shop_id,request_id) do nothing;
 if not found then return jsonb_build_object('duplicate',true,'balance',v_balance,'currency',v_currency); end if;
 select coalesce(sum(case when entry_type='charge' then amount else -amount end),0)
 into v_balance from private.whatsapp_customer_credit_entries where account_id=v_account_id;
 update private.whatsapp_customer_credit_accounts set updated_at=now() where id=v_account_id;
 return jsonb_build_object('duplicate',false,'balance',v_balance,'currency',v_currency);
end; $$;

create or replace function public.whatsapp_customer_credit_summary(p_sender_hash text)
returns table(customer_name text,outstanding numeric,currency text,last_activity timestamptz)
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid;
begin
 select s.id into v_shop_id from private.whatsapp_merchant_operators o
 join public.shops s on s.id=o.shop_id
 where o.sender_hash=p_sender_hash and o.status='active' and s.status='active'
 order by o.linked_at desc limit 1;
 if v_shop_id is null then raise exception 'WhatsApp operator not linked'; end if;
 return query select a.customer_name,
 sum(case when e.entry_type='charge' then e.amount else -e.amount end),
 s.currency,max(e.created_at)
 from private.whatsapp_customer_credit_accounts a join public.shops s on s.id=a.shop_id
 join private.whatsapp_customer_credit_entries e on e.account_id=a.id
 where a.shop_id=v_shop_id group by a.id,a.customer_name,s.currency
 having sum(case when e.entry_type='charge' then e.amount else -e.amount end)>0
 order by max(e.created_at) desc limit 30;
end; $$;
revoke all on function public.whatsapp_customer_credit_add(text,text,text,text,text,numeric,uuid,text) from public,anon,authenticated;
revoke all on function public.whatsapp_customer_credit_cash_payment(text,text,numeric,uuid,text) from public,anon,authenticated;
revoke all on function public.whatsapp_customer_credit_summary(text) from public,anon,authenticated;
grant execute on function public.whatsapp_customer_credit_add(text,text,text,text,text,numeric,uuid,text) to service_role;
grant execute on function public.whatsapp_customer_credit_cash_payment(text,text,numeric,uuid,text) to service_role;
grant execute on function public.whatsapp_customer_credit_summary(text) to service_role;