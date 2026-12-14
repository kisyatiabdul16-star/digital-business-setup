alter table private.finance_payroll_runs add column if not exists payment_reference text;
alter table private.finance_payroll_runs add column if not exists payment_method text;
alter table private.finance_refund_requests add column if not exists provider_submitted_at timestamptz;
alter table private.finance_refund_requests add column if not exists settled_at timestamptz;
create or replace function public.finance_assert_shop_owner(p_shop_id uuid)
returns void language plpgsql security definer set search_path=''
as $$ begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not exists(select 1 from public.shops where id=p_shop_id and owner_id=auth.uid()) then raise exception 'Shop owner permission required'; end if;
end $$;
create or replace function public.finance_record_expense(
 p_shop_id uuid,p_request_id uuid,p_expense_reference text,p_amount numeric,p_description text,
 p_expense_date date default current_date,p_currency text default 'TZS',p_category_id uuid default null,
 p_payee text default null,p_payment_method text default null,p_payment_reference text default null
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_expense uuid; v_entry uuid; v_cash uuid; v_expacct uuid; v_old uuid;
begin
 perform public.finance_assert_shop_owner(p_shop_id);
 if p_request_id is null or p_amount is null or p_amount<=0 or nullif(trim(p_description),'') is null or nullif(trim(p_expense_reference),'') is null then raise exception 'Invalid expense details'; end if;
 if p_currency !~ '^[A-Z]{3}$' then raise exception 'Invalid currency'; end if;
 select id into v_old from private.finance_expenses where shop_id=p_shop_id and request_id=p_request_id;
 if v_old is not null then return jsonb_build_object('ok',true,'duplicate',true,'expense_id',v_old); end if;
 if p_category_id is not null and not exists(select 1 from private.finance_expense_categories where id=p_category_id and shop_id=p_shop_id and is_active) then raise exception 'Invalid expense category'; end if;
 insert into private.finance_accounts(shop_id,account_code,account_name,account_type,currency,is_system) values(p_shop_id,'EXPENSES-'||p_currency,'Business expenses','expense',p_currency,true) on conflict(shop_id,account_code) do update set is_active=true returning id into v_expacct;
 insert into private.finance_accounts(shop_id,account_code,account_name,account_type,currency,is_system) values(p_shop_id,'CASH-'||p_currency,'Cash and bank','asset',p_currency,true) on conflict(shop_id,account_code) do update set is_active=true returning id into v_cash;
 insert into private.finance_journal_entries(shop_id,entry_reference,entry_date,currency,description,source_type,request_id,status,actor_user_id) values(p_shop_id,'EXP-'||p_expense_reference,p_expense_date,p_currency,p_description,'expense',p_request_id,'draft',auth.uid()) returning id into v_entry;
 insert into private.finance_journal_lines(journal_entry_id,shop_id,account_id,line_description,debit) values(v_entry,p_shop_id,v_expacct,p_description,p_amount);
 insert into private.finance_journal_lines(journal_entry_id,shop_id,account_id,line_description,credit) values(v_entry,p_shop_id,v_cash,'Payment: '||coalesce(p_payment_method,'unspecified'),p_amount);
 update private.finance_journal_entries set status='posted',posted_at=now() where id=v_entry;
 insert into private.finance_expenses(shop_id,category_id,expense_reference,expense_date,amount,currency,payee,description,payment_method,payment_reference,request_id,actor_user_id,journal_entry_id)
 values(p_shop_id,p_category_id,p_expense_reference,p_expense_date,p_amount,p_currency,p_payee,p_description,p_payment_method,p_payment_reference,p_request_id,auth.uid(),v_entry) returning id into v_expense;
 return jsonb_build_object('ok',true,'duplicate',false,'expense_id',v_expense,'journal_entry_id',v_entry,'status','posted');
end $$;
create or replace function public.finance_add_employee(p_shop_id uuid,p_employee_reference text,p_full_name text,p_base_pay numeric,p_job_title text default null,p_phone text default null,p_pay_frequency text default 'monthly',p_currency text default 'TZS')
returns uuid language plpgsql security definer set search_path=''
as $$ declare v_id uuid; begin
 perform public.finance_assert_shop_owner(p_shop_id);
 if nullif(trim(p_employee_reference),'') is null or nullif(trim(p_full_name),'') is null or p_base_pay<0 then raise exception 'Invalid employee details'; end if;
 insert into private.finance_employees(shop_id,employee_reference,full_name,base_pay,job_title,phone,pay_frequency,pay_currency) values(p_shop_id,trim(p_employee_reference),trim(p_full_name),p_base_pay,p_job_title,p_phone,p_pay_frequency,p_currency) returning id into v_id;
 return v_id;
end $$;
create or replace function public.finance_create_payroll_run(p_shop_id uuid,p_request_id uuid,p_run_reference text,p_period_start date,p_period_end date,p_items jsonb,p_currency text default 'TZS')
returns jsonb language plpgsql security definer set search_path=''
as $$ declare v_run uuid; v_item jsonb; v_emp uuid; v_gross numeric; v_ded numeric; v_gt numeric:=0; v_dt numeric:=0; v_n int:=0; v_old uuid;
begin
 perform public.finance_assert_shop_owner(p_shop_id);
 if p_request_id is null or p_period_end<p_period_start or p_items is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Invalid payroll run'; end if;
 select id into v_old from private.finance_payroll_runs where shop_id=p_shop_id and request_id=p_request_id;
 if v_old is not null then return jsonb_build_object('ok',true,'duplicate',true,'payroll_run_id',v_old); end if;
 insert into private.finance_payroll_runs(shop_id,run_reference,period_start,period_end,currency,request_id,actor_user_id) values(p_shop_id,p_run_reference,p_period_start,p_period_end,p_currency,p_request_id,auth.uid()) returning id into v_run;
 for v_item in select value from jsonb_array_elements(p_items) loop
  v_emp:=(v_item->>'employee_id')::uuid; v_gross:=(v_item->>'gross_pay')::numeric; v_ded:=coalesce((v_item->>'deductions')::numeric,0);
  if v_gross<0 or v_ded<0 or v_ded>v_gross then raise exception 'Invalid payroll item values'; end if;
  if not exists(select 1 from private.finance_employees where id=v_emp and shop_id=p_shop_id and employment_status='active') then raise exception 'Employee is not active in this shop'; end if;
  insert into private.finance_payroll_items(payroll_run_id,shop_id,employee_id,gross_pay,deductions,deduction_breakdown) values(v_run,p_shop_id,v_emp,v_gross,v_ded,coalesce(v_item->'deduction_breakdown','{}'::jsonb));
  v_gt:=v_gt+v_gross; v_dt:=v_dt+v_ded; v_n:=v_n+1;
 end loop;
 update private.finance_payroll_runs set gross_total=v_gt,deduction_total=v_dt,net_total=v_gt-v_dt where id=v_run;
 return jsonb_build_object('ok',true,'duplicate',false,'payroll_run_id',v_run,'employees',v_n,'gross_total',v_gt,'deduction_total',v_dt,'net_total',v_gt-v_dt,'status','draft');
end $$;
create or replace function public.finance_approve_payroll_run(p_shop_id uuid,p_run_id uuid)
returns jsonb language plpgsql security definer set search_path=''
as $$ begin perform public.finance_assert_shop_owner(p_shop_id); update private.finance_payroll_runs set status='approved',approved_at=now() where id=p_run_id and shop_id=p_shop_id and status='draft'; if not found then raise exception 'Payroll run not found or not in draft'; end if; return jsonb_build_object('ok',true,'status','approved'); end $$;
create or replace function public.finance_upsert_tax_profile(p_shop_id uuid,p_tax_name text,p_tax_type text,p_configuration jsonb,p_effective_from date default current_date,p_tax_identifier text default null,p_effective_to date default null)
returns uuid language plpgsql security definer set search_path=''
as $$ declare v_id uuid; begin perform public.finance_assert_shop_owner(p_shop_id); if nullif(trim(p_tax_name),'') is null or nullif(trim(p_tax_type),'') is null or jsonb_typeof(p_configuration)<>'object' then raise exception 'Invalid tax profile'; end if; insert into private.finance_tax_profiles(shop_id,tax_name,tax_type,configuration,effective_from,effective_to,tax_identifier,reviewed_by,reviewed_at) values(p_shop_id,p_tax_name,p_tax_type,p_configuration,p_effective_from,p_effective_to,p_tax_identifier,auth.uid(),now()) returning id into v_id; return v_id; end $$;
create or replace function public.finance_request_refund(p_shop_id uuid,p_payment_intent_id uuid,p_request_id uuid,p_request_reference text,p_amount numeric,p_currency text,p_reason text)
returns jsonb language plpgsql security definer set search_path=''
as $$ declare v_intent private.order_payment_intents%rowtype; v_reserved numeric; v_id uuid; v_old uuid;
begin perform public.finance_assert_shop_owner(p_shop_id);
 if p_amount<=0 or nullif(trim(p_reason),'') is null or p_request_id is null then raise exception 'Invalid refund request'; end if;
 select id into v_old from private.finance_refund_requests where shop_id=p_shop_id and request_id=p_request_id; if v_old is not null then return jsonb_build_object('ok',true,'duplicate',true,'refund_request_id',v_old); end if;
 select * into v_intent from private.order_payment_intents where id=p_payment_intent_id and shop_id=p_shop_id for update;
 if not found or v_intent.status<>'verified' or v_intent.currency<>p_currency then raise exception 'Only verified matching-currency payment intents can be refunded'; end if;
 select coalesce((select sum(amount) from private.order_payment_refunds where payment_intent_id=p_payment_intent_id),0)+coalesce((select sum(amount) from private.finance_refund_requests where payment_intent_id=p_payment_intent_id and status in ('approved','submitted')),0) into v_reserved;
 if p_amount+v_reserved>v_intent.amount then raise exception 'Refund exceeds remaining captured amount'; end if;
 insert into private.finance_refund_requests(shop_id,payment_intent_id,request_reference,request_id,amount,currency,reason,requested_by) values(p_shop_id,p_payment_intent_id,p_request_reference,p_request_id,p_amount,p_currency,p_reason,auth.uid()) returning id into v_id;
 return jsonb_build_object('ok',true,'duplicate',false,'refund_request_id',v_id,'status','requested');
end $$;
create or replace function public.finance_approve_refund(p_shop_id uuid,p_refund_request_id uuid)
returns jsonb language plpgsql security definer set search_path=''
as $$ begin perform public.finance_assert_shop_owner(p_shop_id); update private.finance_refund_requests set status='approved',approved_by=auth.uid(),updated_at=now() where id=p_refund_request_id and shop_id=p_shop_id and status='requested'; if not found then raise exception 'Refund request not found or not requested'; end if; return jsonb_build_object('ok',true,'status','approved','note','Provider settlement remains required'); end $$;
create or replace function public.finance_report_snapshot(p_shop_id uuid,p_from date,p_to date)
returns jsonb language plpgsql security definer set search_path=''
as $$ declare v_result jsonb; begin perform public.finance_assert_shop_owner(p_shop_id); if p_to<p_from then raise exception 'Invalid report period'; end if;
 select jsonb_build_object('from',p_from,'to',p_to,'by_currency',coalesce((select jsonb_agg(jsonb_build_object('currency',c.currency,'expenses',c.expenses,'payroll_net',c.payroll_net,'journal_debits',c.debits,'journal_credits',c.credits)) from (select cur.currency,coalesce((select sum(e.amount) from private.finance_expenses e where e.shop_id=p_shop_id and e.status='recorded' and e.currency=cur.currency and e.expense_date between p_from and p_to),0) expenses,coalesce((select sum(r.net_total) from private.finance_payroll_runs r where r.shop_id=p_shop_id and r.status='paid' and r.currency=cur.currency and r.period_start between p_from and p_to),0) payroll_net,coalesce((select sum(l.debit) from private.finance_journal_lines l join private.finance_journal_entries j on j.id=l.journal_entry_id where j.shop_id=p_shop_id and j.status='posted' and j.currency=cur.currency and j.entry_date between p_from and p_to),0) debits,coalesce((select sum(l.credit) from private.finance_journal_lines l join private.finance_journal_entries j on j.id=l.journal_entry_id where j.shop_id=p_shop_id and j.status='posted' and j.currency=cur.currency and j.entry_date between p_from and p_to),0) credits from (select currency from private.finance_expenses where shop_id=p_shop_id union select currency from private.finance_payroll_runs where shop_id=p_shop_id union select currency from private.finance_journal_entries where shop_id=p_shop_id) cur)c),'[]'::jsonb)) into v_result; return v_result; end $$;
revoke all on function public.finance_assert_shop_owner(uuid) from public,anon,authenticated;
revoke all on function public.finance_record_expense(uuid,uuid,text,numeric,text,date,text,uuid,text,text,text) from public,anon,authenticated;
revoke all on function public.finance_add_employee(uuid,text,text,numeric,text,text,text,text) from public,anon,authenticated;
revoke all on function public.finance_create_payroll_run(uuid,uuid,text,date,date,jsonb,text) from public,anon,authenticated;
revoke all on function public.finance_approve_payroll_run(uuid,uuid) from public,anon,authenticated;
revoke all on function public.finance_upsert_tax_profile(uuid,text,text,jsonb,date,text,date) from public,anon,authenticated;
revoke all on function public.finance_request_refund(uuid,uuid,uuid,text,numeric,text,text) from public,anon,authenticated;
revoke all on function public.finance_approve_refund(uuid,uuid) from public,anon,authenticated;
revoke all on function public.finance_report_snapshot(uuid,date,date) from public,anon,authenticated;
grant execute on function public.finance_record_expense(uuid,uuid,text,numeric,text,date,text,uuid,text,text,text) to authenticated;
grant execute on function public.finance_add_employee(uuid,text,text,numeric,text,text,text,text) to authenticated;
grant execute on function public.finance_create_payroll_run(uuid,uuid,text,date,date,jsonb,text) to authenticated;
grant execute on function public.finance_approve_payroll_run(uuid,uuid) to authenticated;
grant execute on function public.finance_upsert_tax_profile(uuid,text,text,jsonb,date,text,date) to authenticated;
grant execute on function public.finance_request_refund(uuid,uuid,uuid,text,numeric,text,text) to authenticated;
grant execute on function public.finance_approve_refund(uuid,uuid) to authenticated;
grant execute on function public.finance_report_snapshot(uuid,date,date) to authenticated;
