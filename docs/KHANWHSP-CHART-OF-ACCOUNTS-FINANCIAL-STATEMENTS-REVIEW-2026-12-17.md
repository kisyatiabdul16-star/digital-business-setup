# Khan WhatsApp V1 — Chart of Accounts and Financial Statements Readiness
Date: 2026-12-17

## Scope
Read-only inspection of finance schema, account/journal integrity reconciliation view, and current finance row counts. No production changes, test records, or paid resources were created.

## Schema capabilities confirmed
- `private.finance_accounts` supports account code/name, account type (asset, liability, equity, income, expense), currency, system-account flag, active flag, and unique account code per shop.
- `private.finance_journal_entries` supports dated, currency-specific journals, source type/id, request idempotency, and draft/posted/reversed statuses.
- `private.finance_journal_lines` supports debit/credit lines and account linkage.
- The journal integrity reconciliation view checks line count, debit/credit totals, shop mismatches, account-shop mismatches, and account/journal currency mismatches.
- Previous review confirmed deferred balance enforcement, same-shop/same-currency line validation, and immutability of posted/reversed lines.

## Current production row counts
- Finance accounts: 0
- Journal entries: 0
- Journal lines: 0
- Employees: 0
- Expenses: 0
- Payroll runs: 0
- Tax profiles: 0
- Tax assessments: 0
- Journal integrity reconciliation rows: 0

The empty integrity view means there are no journal headers to reconcile; it is not evidence of a populated, operational chart of accounts.

## Financial statement readiness
- P&L snapshot routine exists, but prior audit showed no eligible transaction data and it uses multiple date bases that require an agreed accounting policy.
- A Balance Sheet was not found or verified.
- A full account-level Trial Balance with opening balances and period movement was not found or verified.
- The account schema supports asset/liability/equity types, but no active chart of accounts exists in the audited project at this time.
- Cash/bank balances cannot be claimed from the current schema alone; bank reconciliation and provider settlement proof are not established by supplier payment references or manual payment notes.

## Important readiness gap
Before the finance module can be described as operational, it needs a controlled chart-of-accounts provisioning process per shop, verified opening balances, account-level ledger balance / trial-balance reporting, and Balance Sheet calculations. Those require explicit accounting mapping and opening-balance policy. Do not seed arbitrary accounts or opening balances into production.

## Next safe work
1. Inspect how system accounts are lazily created by COGS and inventory writeoff posting, and ensure account codes are consistent across modules.
2. Map every journal source type to its intended debit/credit account.
3. Define account provisioning and opening balance policy before implementation.
4. Prepare no-cost disposable tests for posting, reversal, trial balance, and Balance Sheet once an isolated environment is available.

No synthetic data was inserted. No production schema or data was changed.
