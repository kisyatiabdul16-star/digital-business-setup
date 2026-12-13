-- Tighten debt eligibility and make cash-payment request retries idempotent.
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
 if v_order.status not in ('confirmed','completed') then raise exception 'Order is not confirmed or completed'; end if;
 if v_order.payment_status<>'unpaid' then raise exception 'Order payment is not unpaid'; end if;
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
 if exists(select 1 from private.whatsapp_customer_credit_entries
  where shop_id=v_shop_id and request_id=p_request_id) then
  return jsonb_build_object('duplicate',true,'balance',v_balance,'currency',v_currency);
 end if;
 if p_amount>v_balance then raise exception 'Payment exceeds outstanding balance'; end if;
 insert into private.whatsapp_customer_credit_entries(shop_id,account_id,entry_type,amount,currency,
 request_id,note,recorded_by_user_id)
 values(v_shop_id,v_account_id,'cash_payment',p_amount,v_currency,p_request_id,
 nullif(left(btrim(coalesce(p_note,'')),300),''),v_user_id);
 select coalesce(sum(case when entry_type='charge' then amount else -amount end),0)
 into v_balance from private.whatsapp_customer_credit_entries where account_id=v_account_id;
 update private.whatsapp_customer_credit_accounts set updated_at=now() where id=v_account_id;
 return jsonb_build_object('duplicate',false,'balance',v_balance,'currency',v_currency);
end; $$;