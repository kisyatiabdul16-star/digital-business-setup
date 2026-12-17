# Khan WhatsApp V1 — Inventory Subledger vs General Ledger Reconciliation Gap
Date: 2026-12-17
Supabase project: `mrtfagryspzupulbutra`
Repository: `kisyatiabdul16-star/digital-business-setup`

## Scope
Read-only inspection of inventory cost positions, finance accounts/journals, and all inspected journal-posting functions that mention inventory/receipts. No production schema/data changes and no synthetic transactions.

## Current production data
- Inventory cost source position rows: 0
- Remaining costed/uncosted stock units in cost positions: 0
- Remaining inventory cost: 0
- Finance accounts: 0
- Finance journal entries: 0
- Finance journal lines: 0
- Posted journals: 0

There is no live data with which to prove an inventory subledger-to-General-Ledger reconciliation.

## Existing posting coverage found
1. Sale COGS: when an order item receives a complete valued cost snapshot, the COGS function posts debit `COGS-{currency}` / credit `INVENTORY-{currency}`, after checking completed + paid order, one exact verified payment intent, matching sale movement quantity, and full cost allocations.
2. Generic inventory adjustment writeoff: a valued generic `adjustment_out` posts debit `INV-LOSS-{currency}` / credit `INVENTORY-{currency}`.
3. Supplier returns, transfers, and replacement stock have inventory cost-source events/reconciliation logic, but the inspected journal creators do not post the corresponding inventory/AP/transfer-loss journals.

## Critical gap: inventory receipts do not post asset recognition
The inspected purchase receipt cost-layer capture and supplier invoice/landed-cost valuation functions update inventory cost-source valuation. The journal-posting function search found no dedicated receipt/invoice recognition journal that debits Inventory and credits Goods Received Not Invoiced / Accounts Payable when receipt/invoice costs are confirmed.

This means inventory valuation exists as an operational cost subledger, but there is no demonstrated matching GL asset balance for received stock. Later COGS and writeoff functions credit the Inventory asset account, which may be created at sale/writeoff time, without a corresponding receipt-side debit. Therefore the Inventory asset GL balance cannot currently be claimed to reconcile to the inventory cost subledger.

## Other missing GL paths confirmed in inspected posting functions
- Supplier invoice AP recognition and supplier payment settlement.
- Supplier credit note accounting.
- Transfer-loss expense / inventory credit.
- Opening stock / opening balance / owner capital.
- Sales revenue and payment-clearing journal (P&L currently derives gross revenue from completed paid orders with a verified payment intent, rather than a revenue journal).
- Customer refund / item-return COGS reversal remains a separate unresolved lifecycle.

## Why no automatic fix was applied
Receipt valuation may be provisional at PO estimate, later confirmed by supplier invoice, and adjusted by landed cost. The accounting point (goods receipt vs invoice confirmation), GRNI/AP treatment, supplier-credit treatment, and settlement verification must be agreed before posting journals. Posting an asset debit from provisional cost or treating a payment reference as bank-cleared would misstate accounts.

## Required design decisions before implementation
- Define when inventory asset recognition occurs: receipt/GRNI, invoice confirmation/AP, or a controlled accrual-and-revaluation lifecycle.
- Define provisional PO estimate and later invoice/landed-cost variance postings.
- Define supplier payment evidence and bank/cash clearing account policy.
- Define supplier credit-note posting and transfer-loss expense policy.
- Define opening balances and sales revenue/payment-clearing journal lifecycle.
- Add a Trial Balance / Balance Sheet and a reconciliation report comparing valued inventory cost layers against the GL Inventory asset account by shop, currency and period.

## Status
Critical accounting integration gap documented; no code or schema changed. End-to-end financial reconciliation remains untested because production has no inventory cost layers or finance journals. Do not mark the finance/inventory integration as complete until the policy is approved, posting paths are implemented, and isolated transaction tests pass.
