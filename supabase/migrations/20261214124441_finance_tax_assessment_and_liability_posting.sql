alter table private.finance_tax_profiles add column if not exists currency text not null default 'TZS' check(currency ~ '^[A-Z]{3}$');
create table if not exists private.finance_tax_assessments (
 id uuid primary key default gen_random_uuid(), shop_id uuid not null references public.shops(id) on delete restrict,
 tax_profile_id uuid not null references private.finance_tax_profiles(id) on delete restrict,
 assessment_reference text not null, assessment_date date not null default current_date,
 taxable_amount numeric(20,4) not null check(taxable_amount>=0), rate_percent numeric(9,6) not null check(rate_percent>=0 and rate_percent<=100),
 tax_amount numeric(20,4) not null check(tax_amount>=0), currency text not null check(currency ~ '^[A-Z]{3}$'),
 journal_entry_id uuid references private.finance_journal_entries(id) on delete restrict, request_id uuid not null,
 created_by uuid references auth.users(id) on delete set null, created_at timestamptz not null default now(),
 unique(shop_id,request_id),unique(shop_id,assessment_reference)
);
alter table private.finance_tax_assessments enable row level security;
revoke all on private.finance_tax_assessments from public,anon,authenticated;
grant all on private.finance_tax_assessments to service_role;
create index if not exists finance_tax_assessments_shop_date_idx on private.finance_tax_assessments(shop_id,assessment_date desc);
create or replace function public.finance_record_tax_assessment(p_shop_id uuid,p_tax_profile_id uuid,p_request_id uuid,p_assessment_reference text,p_taxable_amount numeric,p_assessment_date date default current_date)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_profile private.finance_tax_profiles%rowtype; v_rate numeric; v_tax numeric; v_id uuid; v_entry uuid; v_exp uuid; v_liab uuid; v_old uuid;
begin
 perform public.finance_assert_shop_owner(p_shop_id);
 if p_request_id is null or p_taxable_amount<0 then raise exception 'Invalid tax assessment'; end if;
 select id into v_old from private.finance_tax_assessments where shop_id=p_shop_id and request_id=p_request_id;
 if v_old is not null then return jsonb_build_object('ok',true,'duplicate',true,'assessment_id',v_old); end if;
 select * into v_profile from private.finance_tax_profiles where id=p_tax_profile_id and shop_id=p_shop_id and is_active and effective_from<=p_assessment_date and (effective_to is null or effective_to>=p_assessment_date);
 if not found then raise exception 'Active tax profile not found for assessment date'; end if;
 if not (v_profile.configuration ? 'rate_percent') then raise exception 'Tax profile must contain configured rate_percent'; end if;
 v_rate:=(v_profile.configuration->>'rate_percent')::numeric;
 if v_rate<0 or v_rate>100 then raise exception 'Configured tax rate must be between 0 and 100'; end if;
 v_tax:=round(p_taxable_amount*v_rate/100,2);
 insert into private.finance_accounts(shop_id,account_code,account_name,account_type,currency,is_system) values(p_shop_id,'TAX-EXPENSE-'||v_profile.currency,'Tax expense','expense',v_profile.currency,true) on conflict(shop_id,account_code) do update set is_active=true returning id into v_exp;
 insert into private.finance_accounts(shop_id,account_code,account_name,account_type,currency,is_system) values(p_shop_id,'TAX-PAYABLE-'||v_profile.currency,'Tax payable','liability',v_profile.currency,true) on conflict(shop_id,account_code) do update set is_active=true returning id into v_liab;
 insert into private.finance_journal_entries(shop_id,entry_reference,entry_date,currency,description,source_type,request_id,status,actor_user_id) values(p_shop_id,'TAX-'||p_assessment_reference,p_assessment_date,v_profile.currency,'Tax assessment: '||v_profile.tax_name,'tax',p_request_id,'draft',auth.uid()) returning id into v_entry;
 if v_tax>0 then
  insert into private.finance_journal_lines(journal_entry_id,shop_id,account_id,debit,line_description) values(v_entry,p_shop_id,v_exp,v_tax,'Tax expense');
  insert into private.finance_journal_lines(journal_entry_id,shop_id,account_id,credit,line_description) values(v_entry,p_shop_id,v_liab,v_tax,'Tax payable');
  update private.finance_journal_entries set status='posted',posted_at=now() where id=v_entry;
 else delete from private.finance_journal_entries where id=v_entry; v_entry:=null; end if;
 insert into private.finance_tax_assessments(shop_id,tax_profile_id,assessment_reference,assessment_date,taxable_amount,rate_percent,tax_amount,currency,journal_entry_id,request_id,created_by)
 values(p_shop_id,p_tax_profile_id,p_assessment_reference,p_assessment_date,p_taxable_amount,v_rate,v_tax,v_profile.currency,v_entry,p_request_id,auth.uid()) returning id into v_id;
 return jsonb_build_object('ok',true,'duplicate',false,'assessment_id',v_id,'taxable_amount',p_taxable_amount,'rate_percent',v_rate,'tax_amount',v_tax,'currency',v_profile.currency,'journal_entry_id',v_entry);
end $$;
revoke all on function public.finance_record_tax_assessment(uuid,uuid,uuid,text,numeric,date) from public,anon,authenticated;
grant execute on function public.finance_record_tax_assessment(uuid,uuid,uuid,text,numeric,date) to authenticated;
