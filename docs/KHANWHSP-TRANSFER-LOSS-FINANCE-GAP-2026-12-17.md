# Khan WhatsApp V1 — Transfer Loss Finance Gap Review
Date: 2026-12-17

## Scope
Read-only review of the current Supabase production definitions for inventory transfer costing and finance posting. No schema, data, or production transactions were changed. No paid development branch was created.

## Confirmed implementation
- `private.capture_inventory_transfer_dispatch_cost()` creates append-only `dispatch_cost_out` events for fully valued source stock, under a per-SKU/location advisory lock.
- Deferred `private.capture_inventory_transfer_receipt_cost()` allocates dispatch cost across good receipts, damaged receipts, and declared in-transit losses. It uses cumulative rounding so the final receipt/loss allocations can reconcile to the dispatch event total.
- `private.capture_inventory_transfer_cost_source()` creates a child `transfer_in` cost source layer and its initial valuation for good/damaged receipt events.
- The transfer cost event validator checks source layer, movement, transfer, SKU, currency, and location consistency.
- Transfer cost events and inventory movements are append-only.
- The transfer receipt RPC records lost units as a `transfer_loss` inventory movement; the deferred cost trigger can create `transfer_loss_cost_out` events for that movement when dispatch cost coverage is complete.

## Confirmed finance gap
The inspected trigger inventory shows a deferred finance journal trigger only for `inventory_cost_source_valuation_events` invoking `private.post_inventory_adjustment_writeoff_journal()`. That function explicitly excludes movements whose reference type is `stock_transfer`.

The inspected finance report includes:
- `sale_cogs` journals,
- `inventory_writeoff` journals for generic adjustment-out,
- expenses, payroll, taxes and verified refunds.

It does not aggregate `inventory_transfer_cost_events` with event type `transfer_loss_cost_out`, nor does the current adjustment writeoff journal function post a journal for transfer loss.

Therefore, the database can track the cost of goods lost in transit in the inventory transfer cost ledger, but the inspected finance posting path does not yet record that loss as a balanced expense / inventory reduction journal or include it in P&L. This is a code-path finding; live transfer rows are currently zero, so no transaction-level behavior was observed.

## Safe next step
Do not patch the accounting automatically. First establish the intended accounting policy and source-of-truth for transfer loss:
1. Expense account mapping (e.g. inventory shrinkage / transfer loss) and whether it should be separate from generic inventory adjustment loss.
2. Whether the journal should post once per transfer loss movement or once per source-layer cost event; idempotency key and aggregation rule.
3. Whether P&L should show a separate transfer-loss line or include it in inventory writeoffs.
4. Treatment when cost coverage is incomplete or provisional (current transfer costing intentionally avoids blocking physical stock receipt when full cost coverage is absent).

Once policy is approved, implement on a no-cost isolated test environment if available, otherwise prepare a rollback-safe migration and test plan before any production change.

## Production data and safety
At the time of this review, previous read-only audits showed no transfer cost events, transfer receipts, or cost source rows. No fake data was inserted. No production changes were made during this review.
