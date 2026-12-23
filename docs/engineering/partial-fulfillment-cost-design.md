# Partial fulfillment COGS and write-off design

Status: design proposal only — no production SQL has been changed.

Related: GitHub issue #27.

## Live-schema findings

The live database currently has the following relevant functions and behavior:

- `private.capture_inventory_sale_cost_allocations()` is triggered after inventory movement inserts, but currently gates allocation on the order being `completed` and on total committed quantity matching the full order-item quantity.
- Partial fulfillment creates `sale_commit` inventory movements while the order remains `confirmed`. The later order-completion function does not call the cost-allocation function. This means partial fulfillment can miss COGS, including after the order is eventually completed.
- `private.capture_inventory_adjustment_out_cost_writeoff()` can return without a valuation event when cost positions have zero/multiple currencies, provisional/unvalued positions, or insufficient valued good units. The stock movement can still exist without a corresponding cost journal.
- Current live inventory/cost source tables returned zero rows during the read-only audit. Therefore these findings are function-path findings, not validated against populated production examples.

## Proposed accounting policy for review

**Preferred default: recognize inventory COGS when the `sale_commit` movement removes stock from on-hand inventory.**

Reason: the current inventory ledger decrements on-hand and reservation at dispatch. Delaying cost recognition until order completion creates a timing mismatch between the stock ledger and expense recognition. If the business's contractual control-transfer point is delivery rather than dispatch, the product/accounting policy must explicitly say so and the inventory movement model must represent stock-in-transit separately. Do not silently treat order completion as delivery.

Damaged/lost stock is not sale COGS. It should use a separate inventory write-off expense account and event source, with the reason and actor retained in the append-only audit trail.

This policy needs owner/accountant approval before implementation.

## Required transaction behavior

### Sale dispatch

1. Process each `sale_commit` movement in the same database transaction as the balance change.
2. Resolve eligible cost-source layers for the exact shop, location, product, and variant (or explicitly documented transfer policy).
3. Lock selected source layers in deterministic FIFO order to prevent concurrent dispatches from consuming the same units.
4. Allocate only the quantity in that movement, never the full order-item quantity by assumption.
5. Split a movement across multiple FIFO layers when required; retain source-layer IDs, quantities, currency, unit cost, and extended cost.
6. Persist an immutable allocation linked to the unique inventory movement ID. Enforce uniqueness so retries cannot duplicate allocations.
7. Post a balanced journal entry in the same transaction, with a unique source key tied to the movement/allocation. Debit COGS and credit inventory valuation.
8. If valuation is missing, ambiguous, provisional, currency-inconsistent, or insufficient, fail the stock commit transaction with a clear error. Do not invent a cost or silently skip the journal.

### Damaged/lost/write-off

1. Keep damaged/lost quantities distinct from good dispatched quantities.
2. For a write-off movement, resolve and lock cost layers under the approved valuation method.
3. Persist a write-off valuation event linked uniquely to the movement and reason.
4. Post a balanced journal (debit write-off expense; credit inventory valuation) in the same transaction.
5. If reliable valuation is unavailable, reject the write-off movement pending cost reconciliation, or use an explicitly approved suspense workflow that blocks period close. Never silently return.
6. Ensure a movement cannot be counted both as sale COGS and write-off expense.

## Idempotency and concurrency invariants

- One source inventory movement can have at most one complete cost-allocation result for its committed quantity.
- Sum of allocation quantities equals the movement's absolute `delta_on_hand` for costed outgoing movements.
- Sum of allocated extended cost equals the journal amount, at currency precision.
- A retried request returns the original result and cannot create extra allocation rows or journals.
- Concurrent dispatches cannot over-consume a cost layer.
- Never aggregate different currencies into one valuation or journal line.
- A failed valuation/journal insert rolls back the stock movement and balance mutation atomically.

## Test matrix before migration

| Scenario | Expected result |
|---|---|
| One dispatch for full quantity | Exact committed quantity allocated; one balanced COGS journal |
| Several partial dispatches | Each movement allocated once; total equals total committed units |
| One movement spanning two FIFO layers | Correct split quantities and extended cost |
| Two concurrent dispatches against same layer | No double consumption; serialization/locking preserves available layer quantity |
| Retry same request | Original result returned; no duplicate movements, allocations, or journals |
| Reuse request ID with changed payload | Explicit mismatch error |
| No cost layer / insufficient valued quantity | Entire stock commit rolls back |
| Provisional or unvalued layer | No silent skip; stock commit blocked |
| Mixed currencies | No mixed-currency valuation; operation blocked or explicitly routed by policy |
| Damaged write-off | Write-off valuation and balanced write-off journal, not sale COGS |
| Lost write-off | Same valuation integrity with distinct reason |
| Repeated write-off request | Idempotent; no duplicate write-off or journal |
| Multiple locations / variants | Cost source scoped to exact inventory identity |
| Journal insertion failure | Movement, allocation and balance changes all roll back |
| Reconciliation | No outgoing costed movement without complete allocation and matching journal |

## Deployment gates

- Approve dispatch vs delivery recognition policy.
- Confirm actual table constraints, unique keys, trigger order, and currency precision against the current schema.
- Implement on a disposable database or deterministic SQL fixture with representative cost layers.
- Run the complete test matrix, including concurrency and forced journal failures.
- Add reconciliation queries and static contract tests.
- Only then prepare a migration for review. No production migration, function replacement, or deployment is authorized by this design note.

## Scope boundary

This is internal inventory cost accounting only. Customer-to-merchant sale payments remain completely outside Khan Digital: no collection, custody, transfer, settlement, verification, payment gateway, refund handling, or customer-payment ledger.

## Additional live-schema verification (2026-12-19)

Read-only catalog inspection confirms the following implementation details:

- The sale_commit cost-allocation trigger is a deferred constraint trigger on private.inventory_movements. It returns unless the order is already completed, the item has no existing unit_cost_snapshot, and aggregate sale_commit quantity equals the full order_items.quantity.
- The later private.post_order_item_cogs_journal() trigger runs after the order-item cost snapshot changes. It independently requires a completed order, allocation quantity equal to ordered quantity, committed movement quantity equal to ordered quantity, every movement fully allocated, and the allocated amount to equal the snapshot. It then posts one journal per order item using source_type='sale_cogs'.
- Consequently, dispatch-level allocation is not a small condition change: the journal posting model is currently order-item aggregate and completion-gated. A safe redesign must choose a movement-level journal source key or explicitly preserve one order-item journal while supporting partial quantities and later additions without duplicate posting.
- The write-off valuation trigger on inventory_movements is an immediate AFTER INSERT trigger. It currently returns without an event if eligible positions have zero or multiple currencies, any provisional/unvalued position, or insufficient good units. The deferred journal trigger only sees valuation events; with no event it returns without a journal. This is the concrete silent-gap path.
- The write-off journal is unique per (shop_id, source_type, source_id) for source_type='inventory_writeoff'; sale COGS has a corresponding unique partial index. Valuation events are unique per (cost_source_layer_id, source_table, source_id, event_type). Allocation rows are unique per (inventory_movement_id, cost_source_layer_id), not by movement alone.
- The live seller_record_order_fulfillment_dispatch and WhatsApp partial-dispatch implementation both reject nonzero damaged/lost quantities; the separate exception/write-off workflow must not be assumed to exist merely because event columns are present.
- The last read-only data audit found no populated inventory balances, cost layers, valuation events, sale allocations, or COGS/write-off journals. Thus the findings above are catalog/function-path verified, not end-to-end transaction verified.

### Design consequences

1. Do not simply remove the completion/full-order gates and reuse the current item-level snapshot/journal trigger. That can create partial snapshots or prevent later partial movements from being posted correctly.
2. Decide whether COGS journals are per dispatch movement or per order item. If per movement, use a unique source key tied to inventory_movement_id and a balanced journal for each fully allocated movement. If per order item, define a durable accumulation/finalization protocol that handles multiple partial dispatches and prevents duplicate or prematurely final journals.
3. For write-offs, valuation must be all-or-nothing for the movement: either all movement units are valued and the journal is posted, or the stock movement must roll back. A durable exception workflow is an alternative only if the stock operation is explicitly blocked from period close and cannot appear as successfully reconciled.
4. The unique valuation-event key spans each source layer, so retries must verify the total quantity/cost already recorded for the movement before treating ON CONFLICT DO NOTHING as success.
5. Run the read-only diagnostic SQL in inventory-cost-reconciliation-audit.sql before and after any implementation; it reports movement-to-allocation/valuation and journal gaps without changing data.

## Damaged/lost fulfillment workflow gap (tracked separately)

A further read-only catalog search found no deployed function whose source references delivery_exception or otherwise records a damaged/lost fulfillment exception. The deployed seller and WhatsApp partial-dispatch functions reject nonzero damaged/lost quantities. The reconciliation view anticipates adjustment_out movements with reference_type='order_fulfillment_exception', but a complete callable, idempotent workflow linking the immutable event, balance decrement, FIFO valuation, and balanced write-off journal is not present in the inspected function catalog.

This is tracked as GitHub issue #29: https://github.com/kisyatiabdul16-star/digital-business-setup/issues/29. It is separate from the COGS/write-off valuation defects in issue #27. The implementation must keep damaged/lost units out of sale_commit quantities and must roll back the event and stock movement if reliable valuation or journal posting fails. No customer-to-merchant sale payment workflow is in scope.

## Reconciliation audit verification update (2026-12-19)

The read-only SQL audit now contains five independent checks:

1. Order-item sale COGS allocation and journal completeness.
2. Adjustment-out write-off valuation and journal completeness.
3. Per-sale-movement allocation quantity and currency completeness.
4. Orphan or misclassified write-off valuation events.
5. Write-off journal currency, posted status, balance, and source amount.

All five SELECT statements were executed against the connected production schema and returned zero rows. This is a successful syntax/execution check only. The cost-source and movement datasets inspected earlier are empty, so the result is not evidence that real populated transactions pass the reconciliation. The audit is intended to become meaningful as soon as representative inventory movements and cost layers exist.

### Current production dataset snapshot

A fresh read-only count query on 2026-12-19 returned zero rows in each of: `private.inventory_movements`, `private.inventory_cost_source_layers`, `private.inventory_cost_source_layer_positions`, `private.inventory_cost_source_valuation_events`, `private.inventory_cost_source_sale_allocations`, and finance journal entries with source type `sale_cogs` or `inventory_writeoff`. This reinforces that production transaction-path testing is not currently possible from existing records; do not interpret the empty reconciliation outputs as proof of correctness.

## Additional write-off journal currency finding (2026-12-19)

Further read-only trigger inspection found a currency mismatch risk in `private.post_inventory_adjustment_writeoff_journal()`:

- The valuation event stores the currency selected from inventory cost-source positions.
- The deferred journal trigger instead reads `public.shops.currency` for the journal entry.
- The write-off valuation trigger enforces exactly one cost-position currency, but does not enforce that it equals the shop currency.
- The journal trigger then posts the same numeric valuation amount in the shop currency, potentially relabeling a cost from another currency without FX conversion.
- It also returns without posting when aggregate write-off cost is less than or equal to zero, even though the adjustment-out stock movement has already been inserted.

The implementation must require an explicit currency policy. Without a documented FX conversion and rate snapshot, valuation currency must match the journal currency and the transaction must fail closed on mismatch. Zero-cost stock must have an explicit approved accounting treatment; it must not silently create a stock movement without a corresponding audit outcome. This finding has been added to issue #27. No production changes were made.

## Active WhatsApp stock-adjustment path (2026-12-19)

The live database contains two service-role WhatsApp stock update functions:

- `private.whatsapp_inventory_update_stock_at_location(...)`
- `private.whatsapp_inventory_update_variant_stock_at_location(...)`

Both accept `subtract` and downward `set` operations. They update the appropriate inventory balance and append an `adjustment_out` movement in the same transaction. Their actor context is resolved through `public.whatsapp_manager_context`; owner, manager and staff roles are accepted, with staff constrained to assigned locations.

The AFTER INSERT write-off valuation trigger then processes eligible adjustment-out movements. Because it silently returns for absent/mixed-currency, provisional/unvalued, or insufficient cost positions, the WhatsApp stock balance reduction can commit without a valuation event or write-off journal. This confirms that the write-off gap affects an active stock-management path. It is still important not to label every manual stock subtraction as a damaged/lost fulfillment exception; those are separate business events. This finding was added to issue #27. No production changes were made.

## Supplier-return cost accounting boundary (2026-12-19)

A separate read-only check found that `private.capture_supplier_return_cost_writeoff()` writes valuation events with `source_table='whatsapp_supplier_claim_returns'`. The only non-internal trigger on `private.inventory_cost_source_valuation_events` is the general adjustment-out write-off journal trigger, and that function explicitly returns unless `source_table='inventory_movements'`. No other deployed trigger or function referencing supplier-claim returns was found that posts the corresponding supplier-return journal.

This should not automatically be booked as generic inventory shrinkage: returned goods may require a supplier credit / payable adjustment. The missing requirement is an explicit, reconcilable accounting outcome linking returned inventory cost to the supplier credit or another approved treatment. This finding was added to issue #27 for accounting review; no production changes were made.
