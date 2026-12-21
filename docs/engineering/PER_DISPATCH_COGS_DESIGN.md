# Per-dispatch COGS design (decision A)

**Status:** Accounting direction selected; design/test artifact only. No production migration or data change.
**Decision:** Recognize COGS for each item-level fulfillment dispatch event, including partial dispatches while an order remains confirmed.

## Accounting contract

- Debit COGS and credit Inventory for the FIFO cost of good units in each dispatch event.
- One item-level fulfillment event gets exactly one COGS journal, even if its quantity spans multiple FIFO layers or multiple source movements.
- Damaged/lost quantities are excluded from sale COGS and use the separate inventory write-off path. Good-sale and write-off quantities must consume source cost positions exactly once.
- Order-item cost snapshots become aggregate reporting only; they must not trigger COGS posting.
- No customer payment, gateway, settlement, COD, refund, or customer-sale-payment workflow is part of this change.
- A money refund does not reverse COGS. Physical returns require a separate inspection/restock policy.

## Current live-definition blockers (read-only inspection)

1. `private.capture_inventory_sale_cost_allocations()` returns unless the order is completed, sale-commit quantity equals the entire order-item quantity, and no allocation already exists for that item. This suppresses legitimate partial dispatch COGS.
2. `private.post_order_item_cogs_journal()` is driven by the order-item cost snapshot, requires full-item allocation, and posts one journal keyed by `sale_cogs + order_item_id`.
3. The unique partial journal index on `(shop_id,source_type,source_id)` for `sale_cogs` can support event-level journals if new entries use the unique fulfillment-event ID as source_id; historical source keys must remain unchanged.
4. Sale allocation rows already link to exact inventory movements and cost layers. Valuation events are append-only with request/source uniqueness.
5. Sale allocation is deferred while generic adjustment-out valuation is immediate. Mixed good/damaged/lost events can observe inconsistent FIFO positions unless one processor owns the entire event.
6. Generic adjustment-out valuation can silently return without a valuation event for mixed currency, unvalued positions, or insufficient cost coverage. Fulfillment-linked events must fail closed.

These are code-path findings, not evidence of a successful production sale lifecycle. Production has no real sale allocation/COGS journals to prove end-to-end behavior.

## Target event model

### Explicit event-to-movement identity

The row in `private.order_fulfillment_item_events` is the item-level accounting dispatch identity. A single dispatch request may contain multiple items, so each item event receives its own COGS journal.

The implementation must explicitly link every sale-commit and damaged/lost adjustment-out movement to that event. Preferred design: nullable `fulfillment_event_id` FK on `private.inventory_movements`, populated inside the same transaction. Insert/validate the event before linked movements. If existing append-only/FK constraints make that unsafe, use a dedicated append-only event-to-movement bridge with unique (event_id,movement_id), shop/order/item validation. Do not infer linkage from timestamps, notes, or random movement request IDs.

### One atomic processor

A private service-only transaction function processes one fulfillment event after its stock movements are written:

1. Lock and validate the event, order, item, shop, and linked movements.
2. Group cost-consuming movements by shop/location/product/variant/currency; acquire advisory transaction locks in deterministic sorted order.
3. Before consuming anything, require one expected currency, confirmed/valued good-stock positions, and sufficient valued quantity for combined sale + write-off consumption.
4. Consume FIFO by source-layer created_at then layer UUID. Partial layer takes use proportional remaining cost rounded to six decimals; the final take consumes the exact remaining cost to prevent rounding residue.
5. Insert sale allocations linked to exact sale movements and append-only valuation events linked to damaged/lost adjustment-out movements. Never consume the same source units twice.
6. Post exactly one balanced journal per item-level event: `source_type='sale_cogs'`, `source_id=fulfillment_event_id`, debit COGS / credit Inventory, with deterministic idempotency keyed to that event.
7. Any validation, allocation, journal, or deferred balance failure rolls back inventory, fulfillment, valuation, allocation, and journal writes together.

The processor is the sole writer for fulfillment-linked FIFO consumption. The generic adjustment-out trigger must explicitly skip fulfillment-linked write-offs to prevent double valuation. Unrelated adjustment-out, supplier-return, and transfer paths remain unchanged until separately regression-tested.

### Idempotency, completion and snapshots

- Keep the existing shop/request/order-item event uniqueness boundary.
- Same request + same payload returns the original committed result with no second movement, allocation, valuation, or journal.
- Same request identity + changed payload is rejected.
- Allocation uniqueness by movement/layer and journal uniqueness by event source are independent database backstops.
- COGS is posted at dispatch commit even when the order is still confirmed.
- Later completion/cancellation releases only undispatched reservations; it cannot reprocess or reverse posted dispatch COGS.
- Order-item snapshots may be updated as aggregate reporting after allocations reconcile; they are not a journal prerequisite.
- Replace the old snapshot-triggered journal path only in a reviewed forward migration after isolated tests. Never rewrite historical journals or allocation rows.

## Isolated test matrix

All fixtures use synthetic shops/users/orders/locations/products/variants/movements/layers/accounts in the disposable PostgreSQL clone. No production orders or stock.

| ID | Scenario | Required assertion |
|---|---|---|
| PD-01 | 10 units @ 100 then 10 @ 120; dispatch 12 | FIFO 10+2; COGS 1,240; balanced journal |
| PD-02 | Same item dispatch 4 then 6 | Two event journals; total allocation 10 |
| PD-03 | First dispatch while order remains confirmed | Allocation + journal commit without order completion |
| PD-04 | Event movements span two locations | Event journal aggregates linked movements; no cross-location FIFO |
| PD-05 | One dispatch spans multiple FIFO layers | One journal, multiple allocation rows, exact FIFO amount |
| PD-06 | Retry identical event payload | Original result; one journal and one allocation set |
| PD-07 | Reuse request with changed payload | Reject with no side effects |
| PD-08 | Two concurrent dispatches compete for stock | Serialized; no overdraw, negative layer, or duplicate journal |
| PD-09 | Insufficient valued units | Entire transaction rolls back |
| PD-10 | Mixed currency or unvalued position | Fail closed; no silent uncosted sale |
| PD-11 | Same SKU in other shop/location/variant | Only exact stream is consumed |
| PD-12 | Good + damaged + lost in one event | Sale COGS + separate write-off; combined consumption equals dispatched quantity |
| PD-13 | Fulfillment-linked write-off reaches generic trigger | Generic trigger skips; central processor values once |
| PD-14 | Journal insert/deferred balance failure | Full rollback including stock and event |
| PD-15 | Partial dispatch then completion | Prior COGS immutable; undispatched reservation released only |
| PD-16 | Partial dispatch then cancellation | Prior COGS remains; no COGS on remainder |
| PD-17 | Multiple events for same order item | Exactly one journal per event; aggregate report sums them |
| PD-18 | Duplicate trigger/replay | Unique constraints preserve exactly-once result |
| PD-19 | Fractional cost across layers/events | Six-decimal totals reconcile without residual drift |
| PD-20 | Seller/manager/service/anon and append-only checks | Only intended internal processor writes; unauthorized access denied |

### Required reconciliation

- sale allocation quantity = linked good sale-commit quantity;
- write-off valuation quantity = linked damaged/lost adjustment-out quantity;
- sale + write-off quantities = event dispatched quantity;
- no negative FIFO units/cost and no cross-shop/location/product/variant/currency consumption;
- exactly one posted balanced COGS journal per item-level dispatch event;
- no journal for failed/unvalued event;
- reservation, movement, fulfillment, valuation, allocation, and journal totals reconcile;
- completion/cancellation creates no second COGS;
- no customer-sale-payment state is read or changed.

## Implementation sequence

1. Capture full current trigger, constraint, index, append-only, and FK graph for movements, fulfillment events, allocations, valuation events, and journals.
2. Implement event-to-movement identity and the central processor only in a disposable branch/clone.
3. Add SQL integration fixtures and a Node concurrency test using independent database connections.
4. Run migration replay against the schema-only clone and the existing inventory/fulfillment/WhatsApp regression suite.
5. Review supplier returns, stock transfers, generic adjustment-outs, legacy sale rows, and aggregate reports.
6. Produce reconciliation/security evidence. Only then prepare a forward migration for separate review.
7. Production deployment requires separate explicit approval.

## Exclusions

No customer-sale payment processing, customer refund or physical-return workflow, supplier payment changes, UI changes, production migration, or production data changes.
