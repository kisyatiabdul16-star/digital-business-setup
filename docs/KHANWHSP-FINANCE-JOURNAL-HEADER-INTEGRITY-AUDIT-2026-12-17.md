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
