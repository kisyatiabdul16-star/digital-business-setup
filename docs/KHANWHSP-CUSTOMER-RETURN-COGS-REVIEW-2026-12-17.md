# Khan WhatsApp V1 — Customer Refund and Returned-Goods Accounting Review
Date: 2026-12-17

## Scope and safety
Read-only inspection of the current Supabase schema, routines, and row counts. No production schema or data was changed. No paid branch or test records were created.

## What exists
- Payment refund request workflow tables: `private.finance_refund_requests` and append-only `private.finance_refund_request_events`.
- Provider-confirmed refund records: `private.order_payment_refunds`.
- Refund request routines: `public.finance_request_refund` and `public.finance_approve_refund`.
- The provider result RPC records a provider-confirmed refund against a payment intent; the earlier audit found this route is service-role-only and there is no deployed AzamPay callback handler yet.
- Supplier-return workflow exists separately: `private.whatsapp_supplier_claim_returns`, with its own inventory cost writeoff reconciliation. This is a return to supplier, not a customer returning goods.

## Customer returned-goods gap
The inspected `public.orders` and `public.order_items` schemas have no customer-return line table or return quantity/status fields. The routine inventory search found refund request/provider refund functions and supplier return handling, but no customer item-return, inspection, restock, or exchange routine.

The order-item cost snapshots and COGS journal are immutable/posted after a verified paid sale. The P&L reduces revenue by confirmed refunds, but no item-specific customer-return workflow was found to determine whether returned goods are sellable, damaged, or not restocked, and how/when their COGS should be reversed.

Therefore, the system can represent a money refund at payment level, but the inspected database does not yet establish a corresponding item-level stock and COGS reversal lifecycle. Do not reverse COGS merely because a payment refund exists: that could overstate inventory if goods were not physically returned or were returned damaged.

## Current production row counts
- Provider-confirmed order refunds: 0
- Finance refund requests: 0
- Supplier claim returns: 0
- Unified sale cost allocations: 0
- Posted sale COGS journals: 0
- Posted generic inventory writeoff journals: 0

These zero counts mean no live transactions were available to validate end-to-end behavior.

## Next work required (no policy assumed)
Before implementation, business policy must specify:
1. Whether a refund requires physical goods return, or can be a goodwill/no-return refund.
2. How returned goods are inspected and classified (sellable, damaged, lost/not received).
3. Which location receives accepted stock and whether inventory is restored through a new append-only movement.
4. How partial item returns, partial refunds, exchanges, and shipping/tax adjustments are represented.
5. How COGS is reversed only for the actual quantity returned to sellable inventory, with a traceable journal reversal linked to original sale COGS.
6. How P&L displays refunds and COGS reversals without double-counting.

Do not implement a guessed policy. Keep provider-confirmed cash refunds separate from physical goods returns, and retain immutable journal history using reversal entries rather than editing posted entries.
