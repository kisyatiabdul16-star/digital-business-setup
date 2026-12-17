# Khan WhatsApp V1 — Journal Posting Matrix Review
Date: 2026-12-17
Supabase project: mrtfagryspzupulbutra
Repository: kisyatiabdul16-star/digital-business-setup

## Read-only scope
Inspected database functions containing INSERTs into private.finance_journal_entries and account creation, including payroll, expenses, tax, inventory writeoffs and sale COGS. No production data or schema was changed. No paid branch was created.

## Existing posting paths

| Source type | Journal logic found | Debit | Credit | Notes |
|---|---|---|---|---|
| expense | finance_record_expense_impl | EXPENSES-{currency} | CASH-{currency} | Posts immediately when expense is recorded. Payment method/reference are recorded as supplied; the function does not verify an external bank/mobile-money settlement. |
| payroll | finance_mark_payroll_paid_impl | PAYROLL-{currency} for gross | CASH-{currency} for net; PAYROLL-LIABILITY-{currency} for deductions | Requires a payment reference, but inspected code does not verify external payment settlement. |
| tax | finance_record_tax_assessment_impl | TAX-EXPENSE-{currency} | TAX-PAYABLE-{currency} | Creates journal only when calculated tax is greater than zero. |
| sale_cogs | post_order_item_cogs_journal | COGS-{currency} | INVENTORY-{currency} | Deferred posting after item cost snapshot; requires completed + paid order, exactly one verified matching payment intent and complete valued sale allocations. |
| inventory_writeoff | post_inventory_adjustment_writeoff_journal | INV-LOSS-{currency} | INVENTORY-{currency} | Deferred posting for valued generic adjustment-out writeoffs; excludes supplier claim, transfer and order movements. |

## Posting paths not found in the inspected journal creators
- Sales revenue / payment clearing journal.
- Supplier invoice accounts payable recognition.
- Supplier invoice payment settlement journal.
- Supplier credit note journal.
- Customer refund journal or customer-return COGS reversal.
- Stock transfer loss expense / inventory credit journal.
- Opening balance, owner capital and retained earnings journal.
- General account-level Trial Balance and Balance Sheet report.

The P&L report currently calculates verified completed-order revenue from orders and verified payment intents, rather than reading a dedicated posted sales-revenue journal. This distinction must remain explicit in reporting.

## Control observations
1. Expense and payroll journal functions credit CASH based on the recorded transaction/payment reference. The inspected functions do not independently validate a bank or mobile-money settlement. The product must not label a supplied reference as provider-confirmed proof.
2. Supplier invoice payment recording is separately marked recording-only in the earlier supplier finance audit; do not infer that a payment record clears a bank liability.
3. COGS and writeoff journal functions are guarded by valuation and inventory reconciliation checks, but there are currently no live source transactions to prove those deferred paths end-to-end.
4. Journal integrity constraints and immutable posted journal controls were previously inspected; current journal table counts remain zero.

## Safe next work
Before implementing missing posting paths, agree the accounting event and evidence rules for each workflow. In particular, decide when an order becomes revenue, how payment clearing accounts reconcile to actual provider settlements, and what evidence is required before cash/bank is credited for expenses or payroll. Do not silently treat references as verified transfers.

No migrations, account templates, journal entries or synthetic transactions were created.