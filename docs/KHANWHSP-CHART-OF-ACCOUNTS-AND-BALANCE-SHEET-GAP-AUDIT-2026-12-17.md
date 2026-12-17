# Khan WhatsApp V1 — Chart of Accounts & Financial Statements Gap Audit
Date: 2026-12-17
Repository: kisyatiabdul16-star/digital-business-setup
Supabase project: mrtfagryspzupulbutra

## Scope
Read-only inspection of database functions, views, journal creation paths, and current finance data. No production rows, accounts, journals, or schema were changed. No paid Supabase branch was created.

## Confirmed account creation / posting paths
The inspected code creates these system accounts when the related transaction workflow runs:
- Payroll: PAYROLL-{currency} expense, CASH-{currency} asset, PAYROLL-LIABILITY-{currency} liability. Payroll journal debits gross payroll, credits net cash paid and deductions payable.
- General expenses: EXPENSES-{currency} expense and CASH-{currency} asset. Expense journal debits expense and credits cash/bank.
- Tax assessment: TAX-EXPENSE-{currency} expense and TAX-PAYABLE-{currency} liability.
- Inventory shrinkage/writeoff: INV-LOSS-{currency} expense and INVENTORY-{currency} asset.
- Sale COGS: COGS-{currency} expense and INVENTORY-{currency} asset.

These are transaction-triggered accounts, not evidence of a complete preconfigured chart of accounts.

## Material gaps found
1. No database view or function matching Balance Sheet, Trial Balance, account balance, or opening balance was found in the public/private catalog query.
2. No dedicated sales-revenue journal posting function was found in the inspected journal-creation paths. The P&L calculates gross revenue from eligible completed, paid orders with a matching verified payment intent; that is report calculation, not a posted revenue journal.
3. No general opening-balance / capital / retained-earnings provisioning path was found in the inspected finance functions.
4. No finance journal posting path was found for supplier invoice/AP, supplier invoice payments, supplier credit notes, customer refunds, or transfer-loss cost. Existing supplier and refund reconciliation work separately documents some of these gaps.
5. Current finance data remains empty in the previously audited shop/project: no accounts, journal entries, journal lines, payroll, expenses, or tax assessments. Therefore no live statement output can be validated.

## What is not concluded
- This does not prove that no account setup or report exists in every application layer; it records the database catalog and function paths inspected.
- It does not prescribe accounting policy for revenue recognition, opening balances, supplier credits, refunds, or transfer losses.
- No account templates, journals, or migrations were added.

## Recommended next checkpoint (no implementation without policy agreement)
Define the minimum accounting policy and account mapping for:
- sales revenue recognition and payment clearing;
- inventory asset, COGS, shrinkage and transfer losses;
- supplier AP, payments and credit notes;
- refunds and customer returns;
- cash/mobile money/bank clearing;
- owner capital, retained earnings and opening balances;
- reporting period basis and multi-currency treatment.

Only after those mappings are agreed should Trial Balance and Balance Sheet logic be designed and tested in an isolated non-production environment.