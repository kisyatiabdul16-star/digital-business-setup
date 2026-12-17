# Khan WhatsApp V1 — Finance Journal Integrity & Inventory Reconciliation Audit
Date: 2026-12-17
Project: Supabase `mrtfagryspzupulbutra`
Scope: Read-only audit. No database/schema changes, no live test transactions, no paid resources created.

## Executive result
The finance journal tables and integrity view are present, but the audited project currently has no finance accounts, journal entries, or journal lines. Consequently the integrity reconciliation view returns no rows. This is an empty-data result, not proof that real postings reconcile end-to-end.

## Observed live counts
- Finance accounts: 0
- Finance journal entries: 0
- Finance journal lines: 0
- Journal integrity reconciliation rows: 0
- Journal integrity status groups: none

## Controls confirmed by database inspection
- Journal line CHECK constraints require each line to carry either a positive debit or a positive credit, not both.
- Deferred constraint triggers run after journal header and line changes and require posted journals to have positive, equal debit and credit totals.
- Journal line scope validation checks that the journal, line and account belong to the same shop and that account currency matches journal currency.
- Posted/reversed journal lines are protected from UPDATE/DELETE by a trigger.
- Journal and account tables have RLS enabled, no policies, and no direct anon/authenticated grants in the inspected grants. Service role has table privileges.
- The existing `private.finance_journal_integrity_reconciliation` view flags posted journals with missing lines, zero debit, unbalanced totals, cross-shop lines/accounts, and currency mismatches.

## Gap requiring design review
The inspected trigger inventory for `private.finance_journal_entries` contains only the deferred balance-check trigger. No dedicated header immutability/state-transition trigger was found. The line immutability trigger checks the current parent status; therefore the database-level protection should be reviewed for whether a posted/reversed journal header can be changed back to draft or have critical fields altered through a privileged path, after which line protections may no longer apply.

This is a structural risk observation, not evidence that any journal has been tampered with. The tables are currently empty. Before changing anything, inspect every service-role and SECURITY DEFINER posting/reversal function, define permitted journal state transitions, and then design a narrow guard that preserves legitimate draft creation and posting while preventing edits to posted/reversed headers except through an explicit reversing workflow.

## Inventory/finance linkage limits
- Prior audits found no live inventory balances, inventory movements, sale COGS allocations, writeoff journals, or completed+paid sales to reconcile.
- Existing automatic COGS/writeoff posting logic is therefore statically inspected only; no real transaction path has been exercised.
- Transfer-loss accounting and customer-return COGS reversal remain documented gaps from earlier reviews.
- Supplier invoice/AP journal lifecycle remains unimplemented pending approved accounting policy.

## Additional posting-path inspection
Read-only inspection of the finance SECURITY DEFINER routines confirmed that:
- Expense posting creates a draft header, inserts balanced lines, then updates the header to `posted`.
- Payroll posting follows the same draft → lines → posted sequence.
- Tax assessment posts a balanced journal when tax is positive; when calculated tax is zero, it deletes the draft header before returning.
- COGS and inventory-writeoff triggers also create draft headers, insert lines, then post.
- The inspected posting functions use an empty search_path and shop-owner checks where applicable. No header reversal routine was identified in this subset.

The zero-tax draft deletion is a legitimate pre-posting cleanup path and must remain possible if a header guard is introduced. The guard should distinguish draft cleanup from edits/deletes of posted or reversed entries. Also verify all remaining functions and service-role workflows before designing the guard.

## Next safe step
Finish inventorying all routines and edge-function paths that can change journal headers, then present a narrowly scoped header immutability/state-transition proposal for approval before any migration.

## Change record
No production data or schema was changed during this audit. No branch or paid Supabase resource was created.


## Edge Function and privilege-path audit
- All 9 active Edge Functions were inspected for direct journal table references. None contains direct SQL/table references to `finance_journal_entries` or `finance_journal_lines`.
- `whatsapp-webhook` is the only inspected Edge Function that invokes a finance posting RPC: `whatsapp_finance_record_expense`.
- That RPC resolves the sender through `private.whatsapp_finance_owner_context`, which requires an active WhatsApp operator whose role is `owner`, whose user ID matches the shop owner, and whose shop is active.
- The WhatsApp expense wrapper is SECURITY DEFINER, uses an empty search_path, and is executable by service_role only (not anon or authenticated).
- The underlying private expense/payroll/tax implementation routines show authenticated EXECUTE grants, but the `private` schema has no USAGE grant for anon/authenticated/service_role in the inspected schema privilege view. Direct PostgREST exposure is therefore not indicated by these grants; retain this as a grant-review item rather than calling it publicly exploitable.
- The public finance SQL wrappers are invoker functions and their private implementations are SECURITY DEFINER; the implementation routines call `finance_assert_shop_owner`, which requires a non-null authenticated user and exact shop ownership.
- No journal reversal function was identified among the inspected routines. The current `reversed` status exists in constraints and read-only protection logic, but an approved reversal lifecycle is not yet evidenced.

## Header guard design implications (not implemented)
A future database guard must preserve the existing workflows:
1. INSERT a new journal only as `draft`.
2. Add lines only while the parent journal is `draft`.
3. Permit the one-way `draft → posted` transition after deferred balancing succeeds.
4. Permit deletion of an unposted draft where an existing workflow requires cleanup (e.g. zero-value tax assessment).
5. Prevent UPDATE/DELETE of a `posted` or `reversed` header, including changing status back to `draft`, changing shop/currency/source/reference/date/description, or clearing `posted_at`.
6. Do not invent a `posted → reversed` transition until the reversal-entry semantics, permissions, idempotency, and audit trail are defined. A reversal should be a separate balanced journal, not mutation of posted lines.

No migration was applied because this guard affects all posting flows and requires a precise approved transition contract.
