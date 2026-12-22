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

The implementation must explicitly link every sale-commit and damaged/lost adjustment-out movement to that event. Preferred design: nullable `fulfillment_event_id` on `private.inventory_movements`, populated inside the same transaction. A simple FK on event ID is not enough: add a unique key on the event tuple `(id, shop_id, order_id, order_item_id)` and a composite FK from `(fulfillment_event_id, shop_id, reference_id, order_item_id)` to that tuple. Add a check that a non-null fulfillment event link is used only by the intended `sale_commit` / `adjustment_out` movement types and matching reference types. Insert/validate the item event before linked movements, then attach the event ID to every movement generated for that item. If existing append-only/FK constraints make the composite FK unsafe, use a dedicated append-only bridge with unique `(event_id,movement_id)` plus equivalent shop/order/item consistency constraints. Do not infer linkage from timestamps, notes, or random movement request IDs.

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

## Additional source-code integration findings (2026-12-22)

The exact current migrations were re-read before implementation. These findings refine the integration plan; they do not change the selected per-dispatch accounting policy.

### Normal good-unit dispatch currently has no explicit event-to-movement link

In `20261218143000_add_partial_order_fulfillment_dispatch_ledger.sql`, `public.seller_record_order_fulfillment_dispatch(...)` currently:

1. Updates the relevant inventory balance.
2. Inserts one or more `sale_commit` movements with independent random movement request IDs.
3. Inserts the `order_fulfillment_item_events` row only after those movements.

The event has the caller's request ID, but the movement rows do not store the event ID or a deterministic event/movement bridge key. The shared order/item identifiers are insufficient as a durable link when an item has multiple partial dispatches. The implementation must therefore change the ordering and add an explicit link in the isolated forward-design branch before any event-level processor can safely identify the sale movements.

Preferred approach remains a nullable `fulfillment_event_id` on `private.inventory_movements`, FK to `private.order_fulfillment_item_events(id)`, with the event inserted first in the same transaction and the ID attached to every sale movement created for that item event. Validate shop/order/item consistency. Do not retrofit historical rows by guessing; historical movement/event associations must remain explicitly unresolved unless a deterministic existing key proves them.

### Damaged/lost delivery exceptions are a separate current workflow

The existing `private.apply_order_fulfillment_exception(...)` path creates a `delivery_exception` event, releases the corresponding outstanding reservation, and inserts `adjustment_out` movements. The ordinary `inventory_movements_capture_adjustment_out_cost_writeoff` AFTER INSERT trigger performs FIFO write-off valuation immediately under the stream advisory lock; the separate `inventory_cost_events_post_adjustment_writeoff_journal` constraint trigger is deferred, and the RPC explicitly forces that journal trigger before verifying the valuation and posted write-off journal. Its movement request IDs are deterministically derived from the exception event ID and location.

**Important correction from live RPC inspection:** `public.seller_record_order_fulfillment_dispatch(...)` accepts non-zero `quantity_damaged` and `quantity_lost` on a `dispatch` event. Its current implementation nevertheless writes `sale_commit` movements for the full `quantity_dispatched`. Therefore, the current dispatch RPC is not restricted to good units, and simply allocating the full sale-commit quantity to COGS would misclassify damaged/lost units. This is a live accounting integration gap that must be resolved before implementation.

The forward design must preserve both supported exception timings:
- **Exception known at dispatch time:** within the same transaction and same item-level `dispatch` event, split the dispatched quantity into good units and damaged/lost units. Only good units may produce sale COGS. Damaged/lost units must be released from reservation and removed through explicit linked write-off movement(s), then valued and journaled through the established write-off path. All sale and write-off movements must carry the same explicit fulfillment event identity; the transaction must roll back as one unit if either accounting path fails.
- **Exception reported later against still-reserved stock:** preserve `private.apply_order_fulfillment_exception(...)` as a separate `delivery_exception` event, consuming only outstanding reserved units and retaining its current release + adjustment-out + immediate FIFO valuation + deferred verified journal behavior.
- **Never** create a sale allocation/COGS for damaged/lost units, and never let the generic write-off trigger and a central processor consume the same source cost positions twice.

The shared FIFO stream lock must serialize good-unit sale allocation and damaged/lost write-off valuation regardless of whether the exception is reported during dispatch or later. The design must explicitly document how each location's reservation is split when one item event spans multiple locations; it must not silently assign all damaged/lost units to an arbitrary location.

**Location-allocation requirement:** the current dispatch payload identifies an item and aggregate good/damaged/lost quantities, but not the location from which each category was picked. The current RPC walks outstanding reservations in sorted location order and consumes the aggregate quantity, which is insufficient evidence for assigning damaged/lost units to a specific location. For a mixed good/damaged/lost dispatch spanning multiple locations, the forward API must either accept an explicit per-location breakdown (with item ID, location ID, good quantity, damaged quantity, lost quantity) and validate each row against that item's outstanding reservation, or reject the ambiguous mixed-location request. It must not invent a category-to-location allocation. All-good legacy dispatches can retain the existing aggregate payload if the existing deterministic reservation walk is preserved and each generated movement is linked to the event.

The shared FIFO stream lock must serialize sale allocation and delivery-exception write-off even though they are distinct RPCs/transactions. Tests must include both orderings (dispatch first, exception first) and concurrent attempts against the same stream.

### Revised minimum integration gates

Before authoring a forward migration, isolated tests must prove:
1. The event row is created before sale movements and every new sale movement has exactly one valid event link.
2. Multi-location movements for one item event all map to the same item event; a request containing multiple items produces one event per item and one COGS journal per event.
3. Same event retry returns the original result and cannot add another movement/allocation/journal; changed payload is rejected.
4. A later delivery exception only consumes the outstanding reservation and posts write-off valuation/journal, without touching prior dispatch allocations or COGS.
5. Dispatch and delivery-exception operations serialize under the same canonical FIFO stream lock; both operation orders reconcile.
6. Historical unlinked movements are not silently assigned to new event journals.
7. All deferred journal-balance constraints are exercised at COMMIT and failure rolls back the event and all inventory/accounting effects.


### Live FIFO lock compatibility and deferred-trigger ownership

The current live sale-allocation trigger and the adjustment-out write-off trigger both use the same advisory lock key derived from `shop_id:location_id:product_id:variant_id`. The new central processor must preserve that exact key derivation for compatibility; introducing a differently namespaced lock would fail to serialize sale COGS against delivery-exception write-offs. For multi-stream events, acquire these same keys in deterministic lexical order before consuming any layer.

The existing sale-allocation constraint trigger is deferred and fires from each `sale_commit` movement. Once an event is linked and the new processor has posted its allocations, that legacy trigger must explicitly skip event-linked movements; otherwise it can allocate again at COMMIT or depend on full-order completion. The existing order-item snapshot COGS trigger must also be prevented from creating a second item-level journal. Preserve it only as a reporting snapshot updater if that behavior is separately safe and tested; it must no longer be the accounting posting authority for newly linked dispatches.

The exception write-off trigger remains the only write-off allocator for legacy unlinked adjustment-outs. For fulfillment-linked exception movements, exactly one processor must own valuation. Because the current exception RPC immediately verifies the write-off journal, a future integrated design must not silently bypass that verification; it must either retain the existing exception processor for the write-off side under the shared stream lock or deliberately refactor both paths together with equivalent atomic verification tests.


### Dispatch request idempotency gap found during source inspection (2026-12-22)

The current `public.seller_record_order_fulfillment_dispatch(...)` implementation checks whether any event already exists for `(shop_id, order_id, request_id)`. If one exists, it immediately returns the stored event rows. It does not compare the incoming item set, quantities, damaged/lost values, or note with the original request. Consequently, reusing the same request ID with a changed payload is currently treated as an ordinary replay rather than rejected. The existing per-item unique constraint prevents duplicate event rows, but it does not prove request-payload identity.

This is a pre-existing dispatch idempotency defect, not a COGS implementation result. Before adding event-level accounting, the isolated forward design must:

1. Persist or deterministically reconstruct a canonical request fingerprint covering the order, sorted unique item IDs, dispatched quantities, damaged/lost quantities, and normalized note.
2. On a repeated request ID, compare the complete canonical payload before returning the original result. Exact match returns the original result; any mismatch raises a stable idempotency conflict and performs no writes.
3. Reject duplicate item IDs in one request rather than allowing ambiguous per-item aggregation.
4. Test same request/same payload, changed quantity, changed item set, changed exception quantities, changed note, and concurrent identical submissions.
5. Keep request idempotency separate from event-journal idempotency: one request may contain multiple item events, and each item event still receives exactly one COGS journal.

Do not claim PD-07 or the dispatch idempotency gate passes until these behaviors are implemented and executed against the disposable PostgreSQL clone.

## Verification checkpoint (2026-12-22, CI #1413)

The schema-only production clone restore now completes successfully after the workflow stopped attempting to grant membership in the reserved `supabase_admin` role. The CI run is:

- Run: [DBS Quality Checks #1413](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50978810786)
- HTML and JavaScript checks: passed.
- Schema-only baseline restore: passed.
- Baseline owners/grants/RLS/extensions/triggers audit: passed.
- Private trigger-function EXECUTE ACL regression: passed.
- Supplier-claim operator-context authorization matrix: passed.
- WhatsApp staff read-scope role matrix: passed.
- WhatsApp cancel-action runtime authorization: passed.
- Atomic damaged/lost fulfillment exception integration/regression: passed.
- Atomic fulfillment exception concurrency: passed.
- Pending migration replay and final migration-history verification were skipped because this design branch does not yet introduce a COGS migration. No COGS implementation tests have run yet.

The successful run validates the clone bootstrap and the listed existing regression suites. It does not validate the proposed COGS processor.

### Read-only production catalog confirmation

A read-only catalog inspection of project `mrtfagryspzupulbutra` confirmed the following current trigger contracts:

- `inventory_movements_capture_sale_cost_allocations` is an `AFTER INSERT`, initially deferred constraint trigger on `private.inventory_movements`.
- `private.capture_inventory_sale_cost_allocations()` exits unless the order is already `completed`; it also exits when any allocation already exists for the order item, when movement quantity is not the full item quantity, or when cost positions are mixed/unvalued/insufficient. This is why it cannot serve as the partial-dispatch processor and why the new event processor must not depend on its silent-return behavior.
- `inventory_movements_capture_adjustment_out_cost_writeoff` is an immediate `AFTER INSERT` trigger. Its function uses the canonical advisory key `shop_id:location_id:product_id:variant_id`, FIFO order `source_layer.created_at, source_layer.id`, and currently returns without a valuation event for mixed currencies, unvalued positions, or insufficient valued quantity.
- `inventory_cost_events_post_adjustment_writeoff_journal` is an initially deferred constraint trigger on `private.inventory_cost_source_valuation_events`; its journal function ignores movements whose `reference_type='order'`, `supplier_claim`, or `stock_transfer`.
- `order_items_post_cogs_journal` fires after `unit_cost_snapshot` is updated. It requires a completed order and full item-level allocation/movement reconciliation, then posts a journal with `source_type='sale_cogs'` and `source_id=order_item_id`.
- The existing unique partial index `finance_journal_sale_cogs_source_uidx` enforces one sale-COGS source key per shop/source type/source ID. Event-level journals can use the fulfillment event ID as source ID without rewriting historical item-level source keys.
- Existing sale-allocation uniqueness is by `(inventory_movement_id,cost_source_layer_id)`; valuation source uniqueness is by `(cost_source_layer_id,source_table,source_id,event_type)`. These are useful backstops but do not replace an explicit event-to-movement identity.

This inspection was read-only. No production schema, data, stock, journal, or migration history was changed.
