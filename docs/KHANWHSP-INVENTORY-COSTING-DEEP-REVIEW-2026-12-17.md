# Khan WhatsApp V1 — Inventory Costing Deep Review
Date: 2026-12-17
Scope: read-only static review of live Supabase definitions and trigger wiring. No database writes, no branch creation, no test fixtures, and no production stock/order/finance data were inserted.

## Confirmed baseline
- No Development Branch was created because the user requested work without added cost.
- Previous read-only checks reported 64 enabled user triggers, 0 disabled user triggers, 0 unvalidated constraints, and 0 invalid indexes.
- Cost reconciliation counters previously returned 0 gaps across inventory coverage, transfers, supplier invoices, supplier returns, supplier replacements, and negative cost positions.
- The current project contains no live purchase receipts, inventory movements, cost layers, cost valuation events, sale allocations, transfer cost events, supplier invoice cost events, or posted sale COGS journals. Therefore, trigger paths are not proven end-to-end against real transactions.

## Static path review
1. Sale cost allocation is deferred until transaction commit. It requires completed + paid order, exact order-item attribution, full movement quantity, one matching currency, fully valued stock, and enough valued quantity. It allocates FIFO from the current source-layer position view, snapshots item cost, and the COGS trigger checks verified payment, allocation quantity/cost, and matching sale movements before posting a double-entry journal.
2. Transfer receipt costing is deferred until after the transfer receipt row exists. It allocates good, damaged, and lost quantities against dispatch source cost events using cumulative cent rounding. Received good/damaged quantities create child transfer-in cost source layers; lost quantity creates a transfer-loss cost-out event.
3. Generic adjustment-out writeoff creates cost valuation writeoff events and has a deferred journal bridge for inventory loss expense / inventory asset. Supplier return writeoff has a cost bridge but is deliberately excluded from the generic adjustment journal trigger.
4. Cost and movement ledgers have immutability triggers. Sale allocation and transfer cost event records are also protected from update/delete/truncate.

## Material gap requiring an accounting decision
The transfer receipt cost function records `transfer_loss_cost_out` and the cost-position model removes the lost stock value from inventory. However, the live trigger inventory shows no finance-journal trigger on `inventory_transfer_cost_events`, and the only valuation-event finance trigger is specifically named and implemented for generic adjustment writeoffs. A function scan found no transfer-loss finance-journal posting path.

This means a transfer loss can reconcile operationally in the cost ledger while its expense may be absent from the finance ledger / P&L. Do not treat the current P&L as complete for transfer-loss scenarios.

Recommended decision to confirm before implementation: should a confirmed lost-in-transfer amount be posted as Dr Inventory Loss / Cr Inventory Asset, with its own source type and idempotency key, or is a different account mapping required? No accounting mapping was changed in this review.

## Testing boundary
- The earlier cent-rounding arithmetic simulations passed three synthetic split scenarios. These validate the arithmetic only, not database trigger execution.
- Full end-to-end tests still require an isolated test database. The available Supabase project has no development branch, and creating one incurs hourly cost. Per the user's instruction, no paid branch was created.
- Do not seed test transactions in production. Next safe no-cost work is to continue static review and migration/source reconciliation; true transactional tests remain blocked until a free isolated environment is available or the user explicitly approves a paid branch.

## Files and migration drift
A separate recovery report and 18-function SQL diagnostic snapshot were committed earlier. The SQL snapshot is not a complete backup or replayable migration. The database migration history and GitHub migration files have significant version drift; do not attempt to replay or regenerate production migrations blindly.


## Additional trigger-order and sale-to-COGS review
Read-only inspection of the current live trigger definitions confirmed:
- `orders_finalize_inventory_reservation` is an AFTER UPDATE OF status trigger. When an order becomes completed, it converts outstanding reservations into `sale_commit` movements and preserves `order_item_id`.
- The order completion guard is BEFORE UPDATE and requires `payment_status='paid'`.
- `inventory_movements_capture_sale_cost_allocations` is a deferred constraint trigger, so it evaluates the sale movements after the order status update and reservation-finalization work have completed in the transaction.
- The allocation routine locks each shop/location/SKU pool in deterministic movement order, checks full valued coverage before allocating, then snapshots the exact aggregated allocation cost.
- The COGS journal trigger runs after the snapshot is populated and independently checks completed/paid order, exactly one matching verified payment intent, sale movement quantity, allocation quantity and allocation value before posting balanced debit/credit lines.
- Cost allocations and snapshots are immutable after creation; movement ledger is append-only.

This is a coherent static trigger sequence, but it is not an executed end-to-end test. There are still zero real paid completed orders with inventory-costed sale movements in the project, so no COGS journal has been exercised against a real transaction.

## No-cost work performed
This review used read-only SQL only. No paid branch was created, no schema/migration was changed, and no production transaction was seeded.
