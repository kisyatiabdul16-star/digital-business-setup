create table if not exists private.finance_accounts (
 id uuid primary key default gen_random_uuid(), shop_id uuid not null references public.shops(id) on delete restrict,
 account_code text not null, account_name text not null,
 account_type text not null check (account_type in ('asset','liability','equity','income','expense')),
 currency text not null default 'TZS' check (currency ~ '^[A-Z]{3}$'),
 is_system boolean not null default false, is_active boolean not null default true, created_at timestamptz not null default now(),
 unique(shop_id, account_code)
);
create table if not exists private.finance_journal_entries (
 id uuid primary key default gen_random_uuid(), shop_id uuid not null references public.shops(id) on delete restrict,
 entry_reference text not null, entry_date date not null default current_date,
 currency text not null default 'TZS' check (currency ~ '^[A-Z]{3}$'), description text not null,
 source_type text, source_id uuid, request_id uuid not null,
 status text not null default 'draft' check (status in ('draft','posted','reversed')),
 actor_user_id uuid references auth.users(id) on delete set null, posted_at timestamptz,
 created_at timestamptz not null default now(), unique(shop_id, request_id), unique(shop_id, entry_reference)
);
create table if not exists private.finance_journal_lines (
 id uuid primary key default gen_random_uuid(), journal_entry_id uuid not null references private.finance_journal_entries(id) on delete restrict,
 shop_id uuid not null references public.shops(id) on delete restrict, account_id uuid not null references private.finance_accounts(id) on delete restrict,
 line_description text, debit numeric(20,4) not null default 0 check (debit >= 0),
 credit numeric(20,4) not null default 0 check (credit >= 0),
 created_at timestamptz not null default now(), check ((debit > 0 and credit = 0) or (credit > 0 and debit = 0))
);
create index if not exists finance_journal_entries_shop_date_idx on private.finance_journal_entries(shop_id, entry_date desc);
create index if not exists finance_journal_lines_entry_idx on private.finance_journal_lines(journal_entry_id);
create table if not exists private.finance_expense_categories (
 id uuid primary key default gen_random_uuid(), shop_id uuid not null references public.shops(id) on delete restrict,
 category_name text not null, is_active boolean not null default true, created_at timestamptz not null default now(),
 unique(shop_id, category_name)
);
create table if not exists private.finance_expenses (
 id uuid primary key default gen_random_uuid(), shop_id uuid not null references public.shops(id) on delete restrict,
 category_id uuid references private.finance_expense_categories(id) on delete restrict,
 expense_reference text not null, expense_date date not null default current_date,
 amount numeric(20,4) not null check (amount > 0), currency text not null default 'TZS' check (currency ~ '^[A-Z]{3}$'),
 payee text, description text not null, payment_method text, payment_reference text,
 status text not null default 'recorded' check (status in ('draft','recorded','voided')),
 request_id uuid not null, actor_user_id uuid references auth.users(id) on delete set null,
 journal_entry_id uuid references private.finance_journal_entries(id) on delete restrict,
 created_at timestamptz not null default now(), unique(shop_id, request_id), unique(shop_id, expense_reference)
);
create table if not exists private.finance_employees (
 id uuid primary key default gen_random_uuid(), shop_id uuid not null references public.shops(id) on delete restrict,
 employee_reference text not null, full_name text not null, phone text, job_title text,
 employment_status text not null default 'active' check (employment_status in ('active','inactive','terminated')),
 pay_currency text not null default 'TZS' check (pay_currency ~ '^[A-Z]{3}$'),
 base_pay numeric(20,4) not null default 0 check (base_pay >= 0),
 pay_frequency text not null default 'monthly' check (pay_frequency in ('weekly','biweekly','monthly','daily')),
 joined_on date, created_at timestamptz not null default now(), unique(shop_id, employee_reference)
);
create table if not exists private.finance_payroll_runs (
 id uuid primary key default gen_random_uuid(), shop_id uuid not null references public.shops(id) on delete restrict,
 run_reference text not null, period_start date not null, period_end date not null,
 currency text not null default 'TZS' check (currency ~ '^[A-Z]{3}$'),
 status text not null default 'draft' check (status in ('draft','approved','paid','cancelled')),
 gross_total numeric(20,4) not null default 0 check (gross_total >= 0),
 deduction_total numeric(20,4) not null default 0 check (deduction_total >= 0),
 net_total numeric(20,4) not null default 0 check (net_total >= 0),
 request_id uuid not null, actor_user_id uuid references auth.users(id) on delete set null,
 approved_at timestamptz, paid_at timestamptz, created_at timestamptz not null default now(),
 unique(shop_id, run_reference), unique(shop_id, request_id), check (period_end >= period_start),
 check (net_total = gross_total - deduction_total)
);
create table if not exists private.finance_payroll_items (
 id uuid primary key default gen_random_uuid(), payroll_run_id uuid not null references private.finance_payroll_runs(id) on delete restrict,
 shop_id uuid not null references public.shops(id) on delete restrict,
 employee_id uuid not null references private.finance_employees(id) on delete restrict,
 gross_pay numeric(20,4) not null check (gross_pay >= 0),
 deductions numeric(20,4) not null default 0 check (deductions >= 0),
 net_pay numeric(20,4) generated always as (gross_pay - deductions) stored,
 deduction_breakdown jsonb not null default '{}'::jsonb, created_at timestamptz not null default now(),
 unique(payroll_run_id, employee_id), check (deductions <= gross_pay)
);
create table if not exists private.finance_tax_profiles (
 id uuid primary key default gen_random_uuid(), shop_id uuid not null references public.shops(id) on delete restrict,
 jurisdiction text not null default 'TZ', tax_name text not null, tax_identifier text, tax_type text not null,
 configuration jsonb not null default '{}'::jsonb, effective_from date not null default current_date,
 effective_to date, is_active boolean not null default true,
 reviewed_by uuid references auth.users(id) on delete set null, reviewed_at timestamptz,
 created_at timestamptz not null default now(), check (effective_to is null or effective_to >= effective_from)
);
create table if not exists private.finance_refund_requests (
 id uuid primary key default gen_random_uuid(), shop_id uuid not null references public.shops(id) on delete restrict,
 payment_intent_id uuid not null references private.order_payment_intents(id) on delete restrict,
 request_reference text not null, request_id uuid not null, amount numeric(20,4) not null check (amount > 0),
 currency text not null check (currency ~ '^[A-Z]{3}$'), reason text not null,
 status text not null default 'requested' check (status in ('requested','approved','submitted','succeeded','failed','rejected')),
 provider_refund_id text, provider_result jsonb not null default '{}'::jsonb,
 requested_by uuid references auth.users(id) on delete set null, approved_by uuid references auth.users(id) on delete set null,
 created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
 unique(shop_id, request_id), unique(shop_id, request_reference)
);
create index if not exists finance_expenses_shop_date_idx on private.finance_expenses(shop_id, expense_date desc);
create index if not exists finance_payroll_runs_shop_period_idx on private.finance_payroll_runs(shop_id, period_start desc);
create index if not exists finance_refunds_shop_status_idx on private.finance_refund_requests(shop_id, status, created_at desc);
create or replace function private.finance_assert_journal_balanced()
returns trigger language plpgsql security invoker set search_path = ''
as $$
declare v_entry_id uuid; v_status text; v_debit numeric; v_credit numeric; v_shop uuid;
begin
 v_entry_id := coalesce(new.id, new.journal_entry_id, old.id, old.journal_entry_id);
 select status, shop_id into v_status, v_shop from private.finance_journal_entries where id=v_entry_id;
 if not found or v_status <> 'posted' then return null; end if;
 if exists (select 1 from private.finance_journal_lines l where l.journal_entry_id=v_entry_id and l.shop_id <> v_shop) then
  raise exception 'Journal line shop mismatch';
 end if;
 select coalesce(sum(debit),0), coalesce(sum(credit),0) into v_debit,v_credit
 from private.finance_journal_lines where journal_entry_id=v_entry_id;
 if v_debit <= 0 or v_debit <> v_credit then raise exception 'Posted journal must have equal positive debit and credit totals'; end if;
 return null;
end $$;
drop trigger if exists finance_journal_balance_header on private.finance_journal_entries;
create constraint trigger finance_journal_balance_header after insert or update on private.finance_journal_entries
deferrable initially deferred for each row execute function private.finance_assert_journal_balanced();
drop trigger if exists finance_journal_balance_lines on private.finance_journal_lines;
create constraint trigger finance_journal_balance_lines after insert or update or delete on private.finance_journal_lines
deferrable initially deferred for each row execute function private.finance_assert_journal_balanced();
create or replace function private.finance_reject_posted_line_mutation()
returns trigger language plpgsql security invoker set search_path = ''
as $$
declare v_status text;
begin
 select status into v_status from private.finance_journal_entries where id=coalesce(old.journal_entry_id,new.journal_entry_id);
 if v_status in ('posted','reversed') then raise exception 'Posted journal lines are immutable; use a reversing entry'; end if;
 return coalesce(new,old);
end $$;
drop trigger if exists finance_journal_lines_immutable on private.finance_journal_lines;
create trigger finance_journal_lines_immutable before update or delete on private.finance_journal_lines
for each row execute function private.finance_reject_posted_line_mutation();
alter table private.finance_accounts enable row level security;
alter table private.finance_journal_entries enable row level security;
alter table private.finance_journal_lines enable row level security;
alter table private.finance_expense_categories enable row level security;
alter table private.finance_expenses enable row level security;
alter table private.finance_employees enable row level security;
alter table private.finance_payroll_runs enable row level security;
alter table private.finance_payroll_items enable row level security;
alter table private.finance_tax_profiles enable row level security;
alter table private.finance_refund_requests enable row level security;
revoke all on private.finance_accounts,private.finance_journal_entries,private.finance_journal_lines,private.finance_expense_categories,
 private.finance_expenses,private.finance_employees,private.finance_payroll_runs,private.finance_payroll_items,
 private.finance_tax_profiles,private.finance_refund_requests from public,anon,authenticated;
grant all on private.finance_accounts,private.finance_journal_entries,private.finance_journal_lines,private.finance_expense_categories,
 private.finance_expenses,private.finance_employees,private.finance_payroll_runs,private.finance_payroll_items,
 private.finance_tax_profiles,private.finance_refund_requests to service_role;
revoke all on function private.finance_assert_journal_balanced() from public,anon,authenticated;
revoke all on function private.finance_reject_posted_line_mutation() from public,anon,authenticated;
