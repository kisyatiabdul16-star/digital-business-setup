alter table private.finance_payroll_runs add column if not exists payment_reference text;
alter table private.finance_payroll_runs add column if not exists payment_method text;
create or replace function public.finance_mark_payroll_paid(p_shop_id uuid,p_run_id uuid,p_payment_method text,p_payment_reference text)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_run private.finance_payroll_runs%rowtype; v_exp uuid; v_cash uuid; v_liab uuid; v_entry uuid;
begin
 perform public.finance_assert_shop_owner(p_shop_id);
 if nullif(trim(p_payment_reference),'') is null then raise exception 'Payment reference required'; end if;
 select * into v_run from private.finance_payroll_runs where id=p_run_id and shop_id=p_shop_id and status='approved' for update;
 if not found then raise exception 'Payroll run not found or not approved'; end if;
 insert into private.finance_accounts(shop_id,account_code,account_name,account_type,currency,is_system) values(p_shop_id,'PAYROLL-'||v_run.currency,'Payroll expense','expense',v_run.currency,true) on conflict(shop_id,account_code) do update set is_active=true returning id into v_exp;
 insert into private.finance_accounts(shop_id,account_code,account_name,account_type,currency,is_system) values(p_shop_id,'CASH-'||v_run.currency,'Cash and bank','asset',v_run.currency,true) on conflict(shop_id,account_code) do update set is_active=true returning id into v_cash;
 insert into private.finance_accounts(shop_id,account_code,account_name,account_type,currency,is_system) values(p_shop_id,'PAYROLL-LIABILITY-'||v_run.currency,'Payroll deductions payable','liability',v_run.currency,true) on conflict(shop_id,account_code) do update set is_active=true returning id into v_liab;
 insert into private.finance_journal_entries(shop_id,entry_reference,entry_date,currency,description,source_type,source_id,request_id,status,actor_user_id) values(p_shop_id,'PAY-'||v_run.run_reference,current_date,v_run.currency,'Payroll payment '||v_run.run_reference,'payroll',p_run_id,gen_random_uuid(),'draft',auth.uid()) returning id into v_entry;
 if v_run.gross_total>0 then insert into private.finance_journal_lines(journal_entry_id,shop_id,account_id,debit,line_description) values(v_entry,p_shop_id,v_exp,v_run.gross_total,'Gross payroll'); end if;
 if v_run.net_total>0 then insert into private.finance_journal_lines(journal_entry_id,shop_id,account_id,credit,line_description) values(v_entry,p_shop_id,v_cash,v_run.net_total,'Net payroll paid'); end if;
 if v_run.deduction_total>0 then insert into private.finance_journal_lines(journal_entry_id,shop_id,account_id,credit,line_description) values(v_entry,p_shop_id,v_liab,v_run.deduction_total,'Payroll deductions payable'); end if;
 update private.finance_journal_entries set status='posted',posted_at=now() where id=v_entry;
 update private.finance_payroll_runs set status='paid',paid_at=now(),payment_method=p_payment_method,payment_reference=p_payment_reference where id=p_run_id;
 return jsonb_build_object('ok',true,'status','paid','payment_reference',p_payment_reference,'journal_entry_id',v_entry);
end $$;
revoke all on function public.finance_mark_payroll_paid(uuid,uuid,text,text) from public,anon,authenticated;
grant execute on function public.finance_mark_payroll_paid(uuid,uuid,text,text) to authenticated;
