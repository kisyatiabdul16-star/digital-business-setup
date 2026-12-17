# Khan WhatsApp V1 — P&L Period-Basis and Journal Mapping Review
Date: 2026-12-17

## Scope
Read-only inspection of `private.finance_report_snapshot_impl(uuid,date,date)`, relevant finance table columns, and journal rows. No production changes or test transactions were made.

## Report calculation verified from current function
The P&L snapshot currently calculates, per currency:
- Gross revenue from completed, paid orders with a matching verified payment intent and exact amount/currency, using `orders.paid_at::date`.
- Refunds from provider-confirmed `order_payment_refunds`, using `created_at::date`.
- COGS from posted `sale_cogs` journal debit lines, using journal `entry_date` and the `COGS-{currency}` account.
- Operating expenses from recorded expenses, using `expense_date`.
- Inventory writeoffs from posted `inventory_writeoff` journal debit lines, using `entry_date` and `INV-LOSS-{currency}`.
- Payroll gross and net from paid payroll runs, using `period_start` (not `paid_at`).
- Tax expense from assessments with a linked journal entry, using `assessment_date`.
- Journal debit/credit totals from all posted journal lines in the period, using `entry_date`.

## Review finding: mixed date bases
The report mixes cash/transaction dates, accounting journal dates, and operational period dates:
- Revenue: payment date.
- Refund: provider refund record date.
- Expense: expense date.
- COGS and inventory writeoff: journal entry date.
- Payroll: payroll period start date, despite the payroll table having `paid_at`.
- Tax: assessment date.

This is not automatically incorrect; it may reflect intended reporting rules. But it means one P&L period may include a payroll cost based on when the work period began, even if payroll was paid outside that period. Likewise a refund or journal reversal can appear in a different period from the original sale. The report needs an explicitly agreed accounting basis (cash, accrual, or a clearly defined operational hybrid) before changing date filters.

## Journal mapping observations
- Current P&L explicitly includes `sale_cogs` and generic `inventory_writeoff` source types.
- The previous transfer-loss review found `transfer_loss_cost_out` is not currently posted as a Finance journal or separately included in P&L.
- The customer-return review found no item-level customer return/restock/COGS reversal lifecycle.
- Journal debit/credit totals are all posted journal lines in the selected date range; they are informational totals, not a substitute for a Balance Sheet or a trial balance with account-level balances.

## Live data limitation
The previous read-only audit found zero provider refunds, refund requests, supplier returns, sale cost allocations, posted sale COGS journals, and posted generic inventory writeoff journals. The current journal-line inspection for `sale_cogs` and `inventory_writeoff` returned no rows. Thus calculations can be inspected in code, but not validated against representative live transactions.

## Recommended next step without changing policy
Document the intended P&L period basis for each class before editing:
1. Revenue: payment date or earned/order completion date.
2. Refunds: provider settlement date or refund confirmation date.
3. COGS and inventory losses: source transaction date or posting date.
4. Payroll: pay date or payroll service period.
5. Taxes: assessment date or payment date.
6. Whether journal debit/credit summary is meant to be a trial balance (if so, it needs account-level balances and opening balances).

Do not change the payroll `period_start` filter or any other accounting basis without approval. No Balance Sheet should be inferred from the current P&L JSON.
