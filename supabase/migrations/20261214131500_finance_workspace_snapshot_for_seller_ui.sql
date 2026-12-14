create or replace function private.finance_workspace_snapshot_impl(p_shop_id uuid)
returns jsonb
language plpgsql
security definer
set search_path=''
as $$
declare v_result jsonb;
begin
  perform public.finance_assert_shop_owner(p_shop_id);
  select jsonb_build_object(
    'employees', coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'reference',e.employee_reference,'name',e.full_name,'job_title',e.job_title,'base_pay',e.base_pay,'currency',e.pay_currency,'frequency',e.pay_frequency,'status',e.employment_status) order by e.created_at desc) from private.finance_employees e where e.shop_id=p_shop_id),'[]'::jsonb),
    'expenses', coalesce((select jsonb_agg(jsonb_build_object('id',x.id,'reference',x.expense_reference,'date',x.expense_date,'amount',x.amount,'currency',x.currency,'description',x.description,'status',x.status) order by x.expense_date desc,x.created_at desc) from (select * from private.finance_expenses where shop_id=p_shop_id order by expense_date desc,created_at desc limit 30)x),'[]'::jsonb),
    'payroll_runs', coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'reference',r.run_reference,'start',r.period_start,'end',r.period_end,'currency',r.currency,'status',r.status,'gross',r.gross_total,'deductions',r.deduction_total,'net',r.net_total) order by r.created_at desc) from (select * from private.finance_payroll_runs where shop_id=p_shop_id order by created_at desc limit 20)r),'[]'::jsonb),
    'tax_profiles', coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'name',t.tax_name,'type',t.tax_type,'configuration',t.configuration,'currency',t.currency,'active',t.is_active) order by t.created_at desc) from private.finance_tax_profiles t where t.shop_id=p_shop_id and t.is_active),'[]'::jsonb),
    'verified_payments', coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'amount',p.amount,'currency',p.currency,'provider',p.provider,'reference',coalesce(p.provider_transaction_id,p.external_reference),'verified_at',p.verified_at) order by p.verified_at desc) from (select * from private.order_payment_intents where shop_id=p_shop_id and status='verified' order by verified_at desc limit 50)p),'[]'::jsonb),
    'refund_requests', coalesce((select jsonb_agg(jsonb_build_object('id',f.id,'payment_intent_id',f.payment_intent_id,'reference',f.request_reference,'amount',f.amount,'currency',f.currency,'reason',f.reason,'status',f.status) order by f.created_at desc) from (select * from private.finance_refund_requests where shop_id=p_shop_id order by created_at desc limit 30)f),'[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$$;
revoke all on function private.finance_workspace_snapshot_impl(uuid) from public,anon,authenticated;
grant execute on function private.finance_workspace_snapshot_impl(uuid) to authenticated;
create or replace function public.finance_workspace_snapshot(p_shop_id uuid)
returns jsonb
language sql
security invoker
set search_path=''
as $$ select private.finance_workspace_snapshot_impl(p_shop_id); $$;
revoke all on function public.finance_workspace_snapshot(uuid) from public,anon,authenticated;
grant execute on function public.finance_workspace_snapshot(uuid) to authenticated;