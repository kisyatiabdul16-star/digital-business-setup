CREATE OR REPLACE FUNCTION private.finance_workspace_snapshot_impl(p_shop_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_result jsonb;
begin
  perform public.finance_assert_shop_owner(p_shop_id);
  select jsonb_build_object(
    'employees', coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'reference',e.employee_reference,'name',e.full_name,'job_title',e.job_title,'base_pay',e.base_pay,'currency',e.pay_currency,'frequency',e.pay_frequency,'status',e.employment_status) order by e.created_at desc) from private.finance_employees e where e.shop_id=p_shop_id),'[]'::jsonb),
    'expenses', coalesce((select jsonb_agg(jsonb_build_object('id',x.id,'reference',x.expense_reference,'date',x.expense_date,'amount',x.amount,'currency',x.currency,'description',x.description,'status',x.status) order by x.expense_date desc,x.created_at desc) from (select * from private.finance_expenses where shop_id=p_shop_id order by expense_date desc,created_at desc limit 30)x),'[]'::jsonb),
    'payroll_runs', coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'reference',r.run_reference,'start',r.period_start,'end',r.period_end,'currency',r.currency,'status',r.status,'gross',r.gross_total,'deductions',r.deduction_total,'net',r.net_total) order by r.created_at desc) from (select * from private.finance_payroll_runs where shop_id=p_shop_id order by created_at desc limit 20)r),'[]'::jsonb),
    'tax_profiles', coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'name',t.tax_name,'type',t.tax_type,'configuration',t.configuration,'currency',t.currency,'active',t.is_active) order by t.created_at desc) from private.finance_tax_profiles t where t.shop_id=p_shop_id and t.is_active),'[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$function$;

CREATE OR REPLACE FUNCTION private.finance_report_snapshot_impl(p_shop_id uuid, p_from date, p_to date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_result jsonb;
BEGIN
  PERFORM public.finance_assert_shop_owner(p_shop_id);
  IF p_from IS NULL OR p_to IS NULL OR p_to<p_from THEN
    RAISE EXCEPTION 'Invalid report period';
  END IF;

  SELECT jsonb_build_object(
    'from',p_from,'to',p_to,
    'by_currency',coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'currency',c.currency,
        'fulfilled_sales_value',c.fulfilled_sales_value,
        'cost_of_goods_sold',c.cogs,
        'gross_profit',calc.gross_profit,
        'operating_expenses',c.operating_expenses,
        'inventory_writeoffs',c.inventory_writeoffs,
        'payroll_gross',c.payroll_gross,
        'payroll_net',c.payroll_net,
        'tax_expense',c.tax_expense,
        'net_profit',calc.net_profit,
        'journal_debits',c.debits,
        'journal_credits',c.credits
      ) ORDER BY c.currency)
      FROM (
        SELECT cur.currency,
          coalesce((
            SELECT sum(o.total_amount)
            FROM public.orders o
            WHERE o.shop_id=p_shop_id AND o.status='completed'
              AND o.currency=cur.currency AND o.created_at::date BETWEEN p_from AND p_to
          ),0)::numeric(24,2) AS fulfilled_sales_value,
          coalesce((
            SELECT sum(l.debit)
            FROM private.finance_journal_lines l
            JOIN private.finance_journal_entries j ON j.id=l.journal_entry_id
            JOIN private.finance_accounts a ON a.id=l.account_id
            WHERE j.shop_id=p_shop_id AND j.status='posted'
              AND j.source_type='sale_cogs' AND j.currency=cur.currency
              AND j.entry_date BETWEEN p_from AND p_to
              AND a.account_code='COGS-'||cur.currency
          ),0)::numeric(24,2) AS cogs,
          coalesce((
            SELECT sum(e.amount) FROM private.finance_expenses e
            WHERE e.shop_id=p_shop_id AND e.status='recorded'
              AND e.currency=cur.currency AND e.expense_date BETWEEN p_from AND p_to
          ),0)::numeric(24,2) AS operating_expenses,
          coalesce((
            SELECT sum(l.debit)
            FROM private.finance_journal_lines l
            JOIN private.finance_journal_entries j ON j.id=l.journal_entry_id
            JOIN private.finance_accounts a ON a.id=l.account_id
            WHERE j.shop_id=p_shop_id AND j.status='posted'
              AND j.source_type='inventory_writeoff' AND j.currency=cur.currency
              AND j.entry_date BETWEEN p_from AND p_to
              AND a.account_code='INV-LOSS-'||cur.currency
          ),0)::numeric(24,2) AS inventory_writeoffs,
          coalesce((
            SELECT sum(r.gross_total) FROM private.finance_payroll_runs r
            WHERE r.shop_id=p_shop_id AND r.status='paid'
              AND r.currency=cur.currency AND r.period_start BETWEEN p_from AND p_to
          ),0)::numeric(24,2) AS payroll_gross,
          coalesce((
            SELECT sum(r.net_total) FROM private.finance_payroll_runs r
            WHERE r.shop_id=p_shop_id AND r.status='paid'
              AND r.currency=cur.currency AND r.period_start BETWEEN p_from AND p_to
          ),0)::numeric(24,2) AS payroll_net,
          coalesce((
            SELECT sum(t.tax_amount) FROM private.finance_tax_assessments t
            WHERE t.shop_id=p_shop_id AND t.currency=cur.currency
              AND t.assessment_date BETWEEN p_from AND p_to
              AND t.journal_entry_id IS NOT NULL
          ),0)::numeric(24,2) AS tax_expense,
          coalesce((
            SELECT sum(l.debit)
            FROM private.finance_journal_lines l
            JOIN private.finance_journal_entries j ON j.id=l.journal_entry_id
            WHERE j.shop_id=p_shop_id AND j.status='posted'
              AND j.currency=cur.currency AND j.entry_date BETWEEN p_from AND p_to
          ),0)::numeric(24,2) AS debits,
          coalesce((
            SELECT sum(l.credit)
            FROM private.finance_journal_lines l
            JOIN private.finance_journal_entries j ON j.id=l.journal_entry_id
            WHERE j.shop_id=p_shop_id AND j.status='posted'
              AND j.currency=cur.currency AND j.entry_date BETWEEN p_from AND p_to
          ),0)::numeric(24,2) AS credits
        FROM (
          SELECT o.currency FROM public.orders o
          WHERE o.shop_id=p_shop_id AND o.status='completed'
          UNION SELECT e.currency FROM private.finance_expenses e WHERE e.shop_id=p_shop_id
          UNION SELECT r.currency FROM private.finance_payroll_runs r WHERE r.shop_id=p_shop_id
          UNION SELECT t.currency FROM private.finance_tax_assessments t WHERE t.shop_id=p_shop_id
          UNION SELECT j.currency FROM private.finance_journal_entries j WHERE j.shop_id=p_shop_id
        ) cur
      ) c
      CROSS JOIN LATERAL (
        SELECT (c.fulfilled_sales_value-c.cogs)::numeric(24,2) AS gross_profit,
               (c.fulfilled_sales_value-c.cogs-c.operating_expenses-
                c.inventory_writeoffs-c.payroll_gross-c.tax_expense)::numeric(24,2) AS net_profit
      ) calc
    ),'[]'::jsonb)
  ) INTO v_result;
  RETURN v_result;
END;
$function$;