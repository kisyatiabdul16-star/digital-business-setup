create or replace function private.finance_assert_journal_balanced()
returns trigger language plpgsql security invoker set search_path = ''
as $$
declare v_entry_id uuid; v_status text; v_debit numeric; v_credit numeric; v_shop uuid;
begin
 if tg_table_name = 'finance_journal_entries' then
   if tg_op = 'DELETE' then v_entry_id := old.id; else v_entry_id := new.id; end if;
 else
   if tg_op = 'DELETE' then v_entry_id := old.journal_entry_id; else v_entry_id := new.journal_entry_id; end if;
 end if;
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
revoke all on function private.finance_assert_journal_balanced() from public,anon,authenticated;
