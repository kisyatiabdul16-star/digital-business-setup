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

The implementation explicitly links each good-unit `sale_commit` movement to its item-level dispatch event. The nullable `fulfillment_event_id` on `private.inventory_movements` is populated in the same transaction. A composite FK ties `(fulfillment_event_id, shop_id, reference_id, order_item_id)` to the event tuple `(id, shop_id, order_id, order_item_id)`, and a check restricts non-null links to `sale_commit` / `order` movements with matching stock deltas. The event is inserted before its linked movements. Damaged/lost quantities remain in the separate delivery-exception workflow and are not linked to a dispatch event. Do not infer linkage from timestamps, notes, or random movement request IDs.

### One atomic processor

A private service-only transaction function processes one fulfillment event after its stock movements are written:

1. Lock and validate the event, order, item, shop, and linked movements.
2. Group cost-consuming movements by shop/location/product/variant/currency; acquire advisory transaction locks in deterministic sorted order.
3. Before allocating COGS, require one expected currency, confirmed/valued good-stock positions, and sufficient valued quantity for every linked sale-commit movement.
4. Consume FIFO by source-layer created_at then layer UUID. Partial layer takes use proportional remaining cost rounded to six decimals; the final take consumes the exact remaining cost to prevent rounding residue.
5. Insert sale allocations only for the exact linked sale movements. The separate delivery-exception workflow continues to create and value damaged/lost adjustment-out movements through its existing write-off path. The two paths must serialize on the same FIFO stream and never consume the same source units twice.
6. Post exactly one balanced journal per item-level event: `source_type='sale_cogs'`, `source_id=fulfillment_event_id`, debit COGS / credit Inventory, with deterministic idempotency keyed to that event.
7. Any validation, allocation, journal, or deferred balance failure rolls back inventory, fulfillment, valuation, allocation, and journal writes together.

The processor is the sole writer for dispatch-linked sale FIFO allocation. The existing adjustment-out FIFO valuation and journal triggers remain responsible for the separate delivery-exception write-off path; shared stream locks serialize both paths. Unrelated generic adjustment-out, supplier-return, and transfer paths remain unchanged until separately regression-tested.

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
| PD-12 | Good dispatch followed by a separate damaged/lost delivery exception | Sale COGS and write-off each post once through their own event path; stock/reservation reconcile |
| PD-13 | Delivery-exception adjustment-out reaches generic write-off trigger | Existing write-off trigger values and journals the exception exactly once |
| PD-14 | Journal insert/deferred balance failure | Full rollback including stock and event |
| PD-15 | Partial dispatch then completion | Prior COGS immutable; undispatched reservation released only |
| PD-16 | Partial dispatch then cancellation | Prior COGS remains; no COGS on remainder |
| PD-17 | Multiple events for same order item | Exactly one journal per event; aggregate report sums them |
| PD-18 | Duplicate trigger/replay | Unique constraints preserve exactly-once result |
| PD-19 | Fractional cost across layers/events | Six-decimal totals reconcile without residual drift |
| PD-20 | Seller/manager/service/anon and append-only checks | Only intended internal processor writes; unauthorized access denied |

### Required reconciliation

- dispatch sale-allocation quantity = linked good sale-commit quantity = dispatch event quantity;
- delivery-exception write-off valuation quantity = its own linked adjustment-out quantity;
- dispatch and delivery-exception stock movements each reconcile to their respective reserved quantities;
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

**Verified current dispatch contract (live RPC definition):** `public.seller_record_order_fulfillment_dispatch(...)` explicitly rejects any non-zero `quantity_damaged` or `quantity_lost` with the message that partial dispatch accepts good units only and damaged/lost stock requires a separate exception workflow. It then commits the full `quantity_dispatched` as `sale_commit` movements and inserts a `dispatch` event with zero damaged/lost quantities. Therefore, under the current contract, `quantity_dispatched` on a `dispatch` event is good sale quantity and may be eligible for sale COGS. The damaged/lost fields on the event table do not mean the current dispatch RPC accepts mixed outcomes.

The forward design must preserve this separation:
- **Normal dispatch event:** only good units are accepted; each item-level dispatch event is linked to its exact sale-commit movement(s), and only those linked good units are allocated to FIFO layers and posted to COGS.
- **Later delivery exception:** preserve `private.apply_order_fulfillment_exception(...)` as a separate `delivery_exception` event, consuming only outstanding reserved units and retaining its current release + adjustment-out + immediate FIFO valuation + deferred verified write-off journal behavior.
- Do not expand normal dispatch to accept damaged/lost quantities as part of this COGS change. Any future mixed-outcome dispatch API would be a separately scoped design requiring explicit per-location good/damaged/lost quantities and its own stock/accounting tests.
- Never create sale allocations/COGS for damaged/lost units, and never let the generic write-off trigger and a central processor consume the same source cost positions twice.

The shared FIFO stream lock must serialize sale allocation and delivery-exception write-off even though they are distinct RPCs/transactions. Tests must include both orderings (dispatch first, exception first) and concurrent attempts against the same stream.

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
### Live RPC contract checkpoint (2026-12-22)

Read-only inspection of the current production definition of `public.seller_record_order_fulfillment_dispatch(uuid,uuid,jsonb,text)` confirmed the explicit guard:
`IF v_damaged<>0 OR v_lost<>0 THEN RAISE EXCEPTION 'Partial dispatch currently accepts good units only; damaged/lost stock requires a separate exception workflow'; END IF;`
It also confirmed that each `sale_commit` movement is currently inserted before its corresponding `dispatch` event. The COGS forward migration must therefore change event ordering (insert event first, then link all movements) without changing the good-units-only public contract. The separate `delivery_exception` RPC remains responsible for damaged/lost stock.

### Isolated implementation checkpoint (2026-12-22, CI #1422)

Forward migration `20261222120000_link_dispatch_events_and_bind_idempotency.sql` is present on the draft PR branch and passed the schema-only production-clone migration replay.

Implemented and verified by `scripts/test_dispatch_event_linkage_and_idempotency.sql`:
- Nullable `inventory_movements.fulfillment_event_id` with a composite FK to the exact event/shop/order/item tuple and a sale-commit shape check.
- New dispatch events are inserted before their location-level sale-commit movements; every new movement carries the exact event ID.
- The existing deferred full-order sale allocator is scoped to unlinked legacy movements, so it does not race the future event-level processor.
- Canonical request payload is stored on each item event. Same payload replay (including reordered item arrays) returns the original result; changed quantity or note rejects with a stable unique-violation conflict.
- Legacy events with no stored payload can be replay-checked by reconstructing the canonical request from their immutable item-event rows.
- Normal dispatch continues to reject damaged/lost quantities.

CI #1422: schema-only restore, migration replay/history verification, dispatch linkage/idempotency integration test, existing damaged/lost exception regression and concurrency tests, and HTML/JavaScript checks all passed.

**Not yet implemented or tested:** FIFO allocation for dispatch events, one COGS journal per fulfillment event, strict fail-closed valuation checks, event-level COGS reconciliation, concurrency between dispatch COGS and delivery-exception write-off, and rollback tests for COGS journal failure. No production migration was run.

### Event-level FIFO COGS checkpoint (2026-12-22, CI #1429)

Forward migration `20261222140000_post_dispatch_event_cogs.sql` and test `scripts/test_dispatch_event_cogs.sql` now pass against the schema-only production clone.

Implemented behavior:
- A deferred, append-only dispatch-event trigger waits until all location movements for the item event exist, then processes the event once.
- It takes FIFO advisory locks in stable stream order, validates the linked movement scope, order currency, valued positions, and available good-unit coverage, then allocates FIFO cost layers.
- It writes one balanced journal per item-level dispatch event using `source_type='sale_cogs'` and `source_id=fulfillment_event_id`.
- It does not change order status, payment state, or legacy order-item cost snapshots.
- The old full-order sale allocator is skipped for event-linked dispatch movements; unlinked historical movements retain the legacy path.
- Journal/valuation failure raises and rolls back the dispatch transaction rather than leaving stock committed without COGS.
- Trigger processor EXECUTE is revoked from PUBLIC, anon, and authenticated.

CI #1429: both HTML/JavaScript checks and schema-only database job passed, including migration replay/history verification, event-link/idempotency integration, per-dispatch FIFO COGS integration, and the existing damaged/lost exception integration/concurrency suites.

### Remaining before this design can be considered complete

- Add explicit mixed-currency and unvalued-layer fail-closed COGS tests.
- Test concurrency between dispatch COGS and delivery-exception write-off on the same FIFO stream (both lock orderings).
- Test cross-shop/location/product/variant isolation and fractional-cost rounding.
- Add a full event-level reconciliation query/test covering movements, allocations, FIFO valuation positions, journal lines, and duplicate/replay conditions.
- Review transfers, supplier returns, generic adjustments, reporting/read models, and order completion/cancellation for any legacy assumptions that conflict with multiple event-level journals per order item.
- Only after those gates pass, prepare a production-ready forward migration for review. Production deployment remains separately gated and is not authorized by this PR work.

### Deterministic multi-location FIFO fixture and strict valuation gates (2026-12-22, CI #1432)

The first run with the new mixed-currency and unvalued-layer assertions (CI #1431) exposed a **test-fixture nondeterminism**, not a production processor defect: Location A and Location B were assigned random UUIDs, while the dispatch RPC intentionally consumes reservations in sorted location UUID order. The test assumed A would sort before B, so a valid B-first reservation walk produced TSh 480 instead of the fixture's assumed TSh 380.

The fixture now uses stable ordered UUIDs for A and B, preserving the explicitly tested reservation ordering. No FIFO production code was changed for this correction.

CI #1432: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50984357479) passed both jobs:
- HTML and JavaScript checks: passed.
- Schema-only production clone restore and baseline audit: passed.
- Both forward migrations replayed in the disposable clone and migration history verified: passed.
- Dispatch event linkage and canonical idempotency integration: passed.
- Per-dispatch FIFO COGS integration: passed, including multi-location/layer FIFO, separate partial-event journals, insufficient coverage rollback, mixed-currency fail-closed, unvalued-layer fail-closed, journal-failure rollback, and legacy snapshot/payment/order-status invariants.
- Existing damaged/lost fulfillment integration and concurrency regression: passed.

The test fixture change does not alter the FIFO policy: reservation consumption remains in stable sorted location order; FIFO layer selection remains per exact shop/location/product/variant stream, ordered by layer creation time and ID.

**Still open:** direct dispatch-vs-delivery-exception concurrency in both operation orders, cross-shop/location/product/variant isolation and fractional rounding coverage, complete event-level reconciliation, and the broader transfer/supplier-return/generic-adjustment/reporting/completion/cancellation review. Production deployment remains unapproved.

### Journal-precision fractional rounding follow-up (2026-12-22, CI #1440)

CI #1440 replayed both PR migrations successfully in the disposable schema-only clone. Dispatch linkage/idempotency and the existing damaged/lost fulfillment and concurrency suites passed. The new fractional-cost case reached all three dispatches and produced:
- FIFO allocations: 3 units, total TSh 0.999999.
- Three event journals: TSh 0.3333, TSh 0.3333, and TSh 0.3334.
- Combined journal debit/credit: TSh 1.0000, balanced.
- Remaining FIFO quantity and value: zero.

The run still failed its fractional assertion. The observed event journal amounts are the expected cumulative-rounding distribution; the next CI replay will validate the assertion against the distribution as a multiset (two 0.3333 entries and one 0.3334), not assume a particular event receives the residual cent fraction. This is a test assertion correction only; the cumulative rounding implementation remains unchanged until the next run confirms it.

CI #1440: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50988316825) — failed at the fractional FIFO assertion; earlier migration replay, dispatch idempotency, and fulfillment exception checks passed. No production database writes or migrations were performed.

### Journal precision and cumulative fractional rounding (2026-12-22, CI #1441)

A live read-only catalog query confirmed that `private.finance_journal_lines.debit` and `credit` are `numeric(20,4)`, while FIFO sale allocations and layer remaining cost are `numeric(24,6)`. Rounding each partial-dispatch journal independently can therefore accumulate a mismatch between total FIFO cost and total posted COGS.

The event processor now:
- keeps each movement/layer allocation at six-decimal precision;
- sums prior item-level dispatch allocations and prior event COGS journal lines;
- assigns the current event the residual needed so cumulative event journals equal the cumulative FIFO allocation total rounded once to four decimals;
- validates the previous cumulative journal debit/credit before posting the next event;
- validates the cumulative allocation/journal total when encountering an existing event journal.

This avoids widening the shared finance journal schema and prevents repeated partial dispatches from accumulating per-event rounding drift. The event that receives the final 0.0001 adjustment can vary with event processing order, but the cumulative posted journal total is deterministic and reconciles.

A fractional test fixture represents 3 units with total FIFO cost 1.000000 using two valid six-decimal valuation entries (1 unit at 0.500000 and 2 units at 0.250000). Three one-unit dispatches allocate 0.999999 in six-decimal FIFO totals; their three four-decimal journal lines sum to 1.0000, with two events at 0.3333 and one at 0.3334. The final FIFO position is exactly zero quantity and zero cost.

CI #1441: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50988939820) passed HTML/JavaScript checks and the complete schema-only database job, including migration replay, dispatch linkage/idempotency, FIFO COGS integration, mixed/unvalued fail-closed checks, fractional cumulative rounding, journal rollback, and existing damaged/lost fulfillment regression/concurrency.

The earlier fractional test failures were test-fixture/expectation issues: first, an invalid seven-decimal valuation violated the ledger's exact-total constraint; then, an order-dependent assertion expected a particular event to receive the rounding residual. Both were corrected without weakening the database constraints or changing the six-decimal FIFO allocation policy.

**Still open:** cross-shop/location/product/variant isolation, complete event-level reconciliation, and the broader transfer/supplier-return/generic-adjustment/reporting/completion/cancellation review. Production deployment remains unapproved.

### Dispatch-vs-exception concurrency in both operation orders (2026-12-22, CI #1465)

Added `scripts/test_dispatch_exception_concurrency.mjs` and wired it into the isolated database CI. The test uses two authenticated database sessions and verifies each contender is actually blocked on the same order lock before releasing the winner.

- **Dispatch wins:** the dispatch transaction consumes the single reservation and commits one linked sale movement plus one event-level COGS journal. The waiting damaged/lost preparation then fails against the now-fulfilled quantity. No exception event, release, adjustment-out, or write-off journal is created.
- **Exception wins:** the damaged/lost exception transaction releases the reservation, posts one adjustment-out movement and one write-off journal. The waiting dispatch then fails its remaining-order/reservation guard. No dispatch event, sale movement, or COGS journal is created.
- Both cases reconcile to exactly one stock consumption: on-hand and reserved end at zero, with no double consumption or negative stock.

CI #1465: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50992682156) passed both HTML/JavaScript and schema-only database jobs. Dispatch event linkage/idempotency, per-dispatch FIFO COGS, and the new dispatch-vs-exception concurrency matrix all passed. The existing damaged/lost exception integration and concurrency suites also passed.

Scope correction: the dispatch RPC remains **good-units-only**. Damaged/lost quantities are rejected from the normal dispatch RPC and must use the separate delivery-exception workflow. The CI migration and assertion now enforce this boundary; no mixed dispatch accounting path is included in Option A.


### Fractional FIFO journal precision — CI #1442 PASS (2026-12-22)

The follow-up replay succeeded. CI #1442 completed with both jobs successful:
- HTML/JavaScript checks: SUCCESS.
- Schema-only clone restore and baseline audit: SUCCESS.
- PR migrations applied and migration-history verification: SUCCESS.
- Dispatch event linkage/idempotency: SUCCESS.
- Per-dispatch FIFO COGS integration, including three partial events with repeating average unit cost: SUCCESS.
- Existing fulfillment exception regression and concurrency: SUCCESS.

The fractional test confirms 3 FIFO units valued at TSh 0.999999 reconcile to three balanced event journals totaling TSh 1.0000, with zero remaining quantity/value. The per-event rounding residual is assigned cumulatively so the combined journal equals the rounded cumulative allocation. No test relies on a particular dispatch receiving the residual 0.0001.

Two unrelated WhatsApp staff read-scope steps were skipped because that migration is not part of this PR. CI #1442: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50989086333).

**Still not complete:** direct dispatch-vs-delivery-exception concurrency in both operation orders, cross-shop/location/product/variant isolation, event-level reconciliation audit, and broader transfer/supplier-return/generic-adjustment/reporting/completion/cancellation review. This remains an isolated PR; no production migration or data change.
### Good-only dispatch scope and concurrency assertion follow-up (2026-12-22)

A fresh read-only inspection of the live production RPC reconfirmed its public contract: `seller_record_order_fulfillment_dispatch` rejects non-zero damaged/lost quantities. Damaged/lost stock remains in the separate delivery-exception workflow. The isolated migration therefore preserves that contract; the COGS processor only accepts good-unit dispatch events. The attempted mixed-dispatch API expansion was removed from the PR branch.

CI #1464 applied both PR migrations to the disposable schema-only clone. Dispatch event linkage/idempotency, per-dispatch FIFO COGS integration, the existing damaged/lost exception integration, and its concurrency regression all passed. The final dispatch-vs-delivery-exception race test failed only on an overly narrow expected error message: when the exception wins, the dispatch RPC correctly stops earlier at `Dispatch exceeds ordered quantity`, before its outstanding-reservation check. The test now accepts either valid guard message while still asserting that the losing operation commits no stock movement or journal.

CI #1464: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50991965128) — failed only at the race-test message assertion. A full rerun is required after the assertion correction. No production schema, data, inventory, finance records, or migration history was changed.
### CI #1467 — good-only contract and concurrency regression PASS (2026-12-22)

After restoring the live good-units-only dispatch contract and correcting the race-test assertion to accept the earlier ordered-quantity guard, CI #1467 completed successfully.

- HTML and JavaScript checks: PASS.
- Production schema/history dump was read-only; isolated schema-only restore and baseline audit: PASS.
- Both PR migrations applied to the disposable clone and migration history verified: PASS.
- Dispatch event linkage and canonical idempotency integration: PASS.
- Per-dispatch FIFO COGS integration, fractional cumulative rounding, fail-closed valuation and journal rollback: PASS.
- Existing damaged/lost delivery-exception integration and concurrency regression: PASS.
- Dispatch-vs-delivery-exception concurrency in both operation orders: PASS.

CI #1467: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50992813828).

**Remaining before any production consideration:** cross-shop/location/product/variant isolation expansion, event-level reconciliation audit, transfer/supplier-return/generic-adjustment/reporting interactions, order completion/cancellation semantics, and final security/ACL review. The PR remains draft; production migration and data are untouched.

### Variant FIFO stream isolation (2026-12-22, CI #1470)

Extended the isolated COGS integration test with a real `private.product_variants` row, variant-specific cost layer, valuation event, reservation movement, and `inventory_variant_balances` row. The dispatch event now proves:
- the sale movement retains the exact `variant_id`;
- the FIFO sale allocation consumes only the matching variant layer;
- the variant balance (not the product-level balance) is decremented;
- the event's COGS journal is exactly TSh 75.0000;
- the matching variant cost position reaches zero quantity and zero remaining cost.

CI #1470: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50993593372) passed the complete schema-only database job and HTML/JavaScript checks. Dispatch linkage/idempotency, base FIFO COGS, fractional cumulative rounding, variant FIFO isolation, and dispatch-vs-exception concurrency all passed.

**Still open:** explicit cross-shop isolation test, full event-level reconciliation across all dispatch/write-off sources, and the broader transfer/supplier-return/generic-adjustment/reporting/completion/cancellation review. Production deployment remains unapproved.
### Legacy snapshot-journal suppression review (2026-12-22)

A read-only trigger-graph review found the legacy `order_items_post_cogs_journal` trigger can run when a completed order later receives aggregate `unit_cost_snapshot` values. Because event-level allocations also satisfy the legacy full-quantity checks after an item is fully dispatched, the legacy function could otherwise post a second journal with `source_id=order_item_id` alongside the event journals.

The isolated COGS migration now replaces that trigger function with a narrow guard: if the order item has any event-linked `sale_commit` movement, the legacy snapshot function returns without posting. Historical/unlinked items retain the legacy behavior. The SQL suite now completes a fully dispatched order, writes aggregate item snapshots, and asserts that no order-item-source duplicate journal appears while all event-source journals remain unchanged. This test is awaiting the next CI replay.

No production function or trigger was changed; the production catalog was inspected read-only.
### CI #1484 — legacy snapshot suppression and event audit PASS (2026-12-22)

CI #1484 passed both jobs after adding the legacy snapshot-journal guard and authenticated-role execution for the fail-closed integration cases.

- Both PR migrations replayed on the disposable schema-only clone; baseline audit and migration-history verification: PASS.
- Dispatch linkage/idempotency and per-dispatch FIFO COGS integration: PASS.
- Legacy completion/snapshot regression: PASS; event-linked items did not receive a duplicate order-item-source COGS journal.
- Variant FIFO isolation, cross-shop tenant boundary, location/product stream checks, fractional rounding, and event-level reconciliation audit: PASS.
- Dispatch-vs-delivery-exception concurrency in both operation orders: PASS.
- HTML/JavaScript checks: PASS.

CI #1484: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50995493767). The unrelated WhatsApp staff read-scope steps were skipped because their migration is outside this PR.

**Remaining review:** cancellation/remainder release semantics, supplier-return and transfer cost interactions, generic adjustment and reporting interactions, and final ACL/append-only review. The PR remains draft; no production migration or data changes.
### Completion/cancellation and adjacent FIFO consumers review (2026-12-22)

Read-only inspection of `private.finalize_order_inventory_reservation()` confirms that on completion/cancellation, outstanding reservation rows are reconciled by location/product/variant/item. Cancellation releases the remaining reservation. Completion also releases the remaining reservation when any fulfillment event exists; only a completion with no fulfillment event commits the full remaining reservation. Therefore a partially dispatched order keeps COGS for already-dispatched good units and releases the undispatched remainder without creating another sale COGS event. An isolated integration case now covers both completion and cancellation after a one-unit partial dispatch; it is awaiting CI.

Adjacent FIFO consumers were reviewed:
- Generic adjustment-out write-offs and transfer dispatch-cost capture use the same advisory-lock key `(shop_id, location_id, product_id, variant_id)` as the dispatch COGS processor, so their source-position consumption serializes.
- Supplier-return write-offs use a source-layer lock and subtract damaged-unit positions in the FIFO position view; they do not consume good-unit positions used by sale COGS.
- Transfer dispatch cost is represented in `inventory_transfer_cost_events` and deducted from source good positions by `inventory_cost_source_layer_positions`; transfer receipt valuation creates destination source layers. The dispatch-cost capture shares the source-stream lock.
- The finance report sums posted `sale_cogs` journals by account and journal date, so event-source COGS journals are included. However, its `fulfilled_sales_value` currently dates completed-order revenue by `orders.created_at`; an order dispatched in a later accounting period can therefore show COGS in the dispatch period and revenue in the order-created period. This PR does not change revenue recognition/report date semantics. That needs a separate explicit accounting decision and possibly a completion/fulfillment timestamp model.

These are source-level compatibility findings, not claims that every adjacent transfer/supplier-return/reporting scenario has a dedicated integration test. The remaining test gap is transfer-dispatch concurrency against a sale dispatch on the same FIFO stream, plus broader cancellation/reporting scenarios.
### CI #1489 — trigger ACL and lifecycle integration PASS (2026-12-22)

CI #1489 passed on head `24cf0b4417e0f549a0439d193dbee8681d03423b`.

- Schema-only production metadata capture and restore: PASS; no business rows were copied into the clone.
- Both PR migrations replayed; baseline owners/grants/RLS/extensions/triggers audit: PASS.
- New private trigger-function EXECUTE ACL regression: PASS. `anon` and `authenticated` cannot directly execute the dispatch COGS processor or legacy snapshot journal trigger function; the authenticated dispatch RPC remains executable; the COGS constraint trigger is deferred.
- Atomic damaged/lost fulfillment exception integration and concurrency regression: PASS.
- Dispatch event linkage/idempotency, per-dispatch FIFO COGS, dispatch-vs-delivery-exception concurrency, and migration-history verification: PASS.
- Existing HTML/JavaScript checks, including WhatsApp inter-branch transfer and partial transfer-receiving source checks: PASS.
- Two WhatsApp staff-read-scope steps were skipped because that separate migration is not part of this PR; they are not COGS checks.

CI #1489: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50997272580).
### Append-only trigger audit and remaining compatibility blocker (2026-12-22)

Read-only production catalog inspection confirms the existing append-only guards are present: inventory movements reject UPDATE/DELETE/TRUNCATE; cost source layers reject UPDATE/DELETE/TRUNCATE; sale allocations reject UPDATE/DELETE/TRUNCATE; valuation events reject UPDATE/DELETE/TRUNCATE; fulfillment item events reject UPDATE/DELETE. Journal lines reject UPDATE/DELETE after posting, while the existing deferred balance triggers validate journal header/line balance.

**Damaged/lost dispatch contract — reverified against live production (2026-12-22):** a fresh read-only `pg_get_functiondef` inspection of the deployed `public.seller_record_order_fulfillment_dispatch(uuid,uuid,jsonb,text)` confirms that it explicitly raises `Partial dispatch currently accepts good units only; damaged/lost stock requires a separate exception workflow` whenever either `quantity_damaged` or `quantity_lost` is nonzero. The isolated PR RPC preserves this good-units-only contract, and the COGS processor correctly values only the dispatched good units. Damaged/lost stock continues through the separate fulfillment-exception workflow. The earlier paragraph claiming production accepts mixed damaged/lost dispatch quantities was stale and has been superseded by this direct function-definition check.

**Dedicated transfer concurrency test added:** `scripts/test_dispatch_transfer_concurrency.mjs` now races the actual seller sale-dispatch RPC against the WhatsApp stock-transfer dispatch RPC on the same shop/location/product FIFO stream, in both winner orders. It asserts one sale allocation and balanced event COGS, one transfer dispatch-cost event, both stock movements, and zero remaining FIFO units/value. This is an isolated integration test and must pass in CI before the concurrency review is considered closed.

The live production catalog inspection was read-only. No production schema, rows, inventory, journals, or migration history were changed.

### CI #1496 — sale/transfer FIFO concurrency and final isolated matrix PASS (2026-12-22)

CI #1496 completed successfully on head `e7fe4be9fe315465c851156fc49f5318c66cab4b`.

- HTML/JavaScript checks: 56/56 PASS.
- Schema-only production metadata capture/restore, baseline audit, PR migration replay and migration-history verification: PASS.
- Dispatch linkage and payload-bound idempotency: PASS.
- Per-dispatch FIFO COGS: PASS, including multi-event partial dispatches, fractional cumulative rounding, matching-variant isolation, cross-shop boundary, location/product stream reconciliation, insufficient/mixed/unvalued FIFO fail-closed behavior, journal-failure rollback, and event-level movement/allocation/journal reconciliation.
- Completion/cancellation after partial dispatch: PASS; undispatched reservations release without duplicate COGS.
- Dispatch-vs-delivery-exception concurrency in both operation orders: PASS.
- Sale-dispatch-vs-WhatsApp-transfer-dispatch FIFO concurrency in both operation orders: PASS; stock and cost positions reconcile.
- Private trigger-function execution ACL regression and existing damaged/lost fulfillment regression: PASS.

The source-level adjacent-consumer review confirms that generic adjustment-out and transfer dispatch cost use the shared FIFO stream lock, while supplier-return write-offs consume damaged positions separately. These adjacent paths were reviewed against their definitions; this run does not claim a dedicated supplier-return-vs-sale or generic-adjustment-vs-sale race test. The reporting-date mismatch remains a separate accounting decision: COGS is dated at dispatch, while fulfilled revenue currently uses order creation date.

CI #1496: [DBS Quality Checks](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/51002569476).

**Release status:** PR #44 remains draft/open and unmerged. Both COGS migrations are still isolated PR artifacts; no production migration, business data, stock, journal, or migration history was changed. Production rollout requires a separate explicit approval.


### P&L revenue/COGS period-basis audit — current live definitions (2026-12-22)

This audit resolves the source-code facts but deliberately does **not** select an unapproved revenue-recognition policy.

#### Verified live reporting behavior

Read-only inspection of `private.finance_report_snapshot_impl(uuid,date,date)` confirms:

- `fulfilled_sales_value` sums the **full `orders.total_amount`** for `status='completed'` where `orders.created_at::date` is in the requested period.
- `cost_of_goods_sold` sums posted `sale_cogs` journal debit lines where `finance_journal_entries.entry_date` is in the requested period.
- The PR #44 event-COGS migration dates each item-level COGS journal using `v_event.created_at::date`.
- The report's `gross_profit` subtracts period COGS from period fulfilled sales; therefore it can compare different underlying order/dispatch cohorts when an order is created in one period and dispatched in another.
- `public.whatsapp_finance_report` delegates to this same implementation. The seven-day WhatsApp manager report is an operational order-activity summary and is not the P&L calculation.

#### Verified workflow/data-model facts

- `public.orders` has `created_at` and `paid_at`, but no `completed_at`, `delivered_at`, or customer-acceptance timestamp.
- `private.order_fulfillment_item_events` has immutable `created_at` and the `dispatch` event type, but no delivery-confirmation timestamp/event.
- `public.seller_record_order_fulfillment_dispatch` only accepts orders in `confirmed` state, commits stock, and inserts a `dispatch` event. The order remains confirmed.
- A separate owner/manager status transition changes `confirmed` to `completed`; the current implementation only updates `orders.status` and does not capture when delivery/control transferred.
- Read-only production counts on 2026-12-22: 2 orders, 1 completed order, 0 dispatch events, 0 delivery-exception events, 0 order sale-commit movements, 0 posted `sale_cogs` journals, 0 supplier returns and 0 supplier-return cost write-offs. There is therefore no representative production transaction to validate this timing with.

#### Accounting guardrail and decision gate

IFRS 15 recognises revenue when a performance obligation is satisfied by transferring control of the promised good/service to the customer. IAS 2 says the carrying amount of inventory sold is recognised as an expense in the period the related revenue is recognised. See the IFRS Foundation summaries:

- IFRS 15: https://www.ifrs.org/issued-standards/list-of-standards/ifrs-15-revenue-from-contracts-with-customers/
- IAS 2: https://www.ifrs.org/issued-standards/list-of-standards/ias-2-inventories/

Accordingly, using the dispatch timestamp for revenue is correct **only when the seller's dispatch event is also the agreed point at which control transfers** (for example, where the sale terms transfer control at carrier hand-off). If dispatch is merely hand-off to a courier while the seller retains control until customer delivery/acceptance, dispatch is not enough evidence to recognise revenue.

Two viable designs remain:

1. **Control transfers at dispatch:** explicitly define and enforce that business/shipping term, then recognise the allocated good-unit transaction price against each dispatch event date. Revenue, event COGS, quantities, discounts and refunds must reconcile by item/event.
2. **Control transfers at delivery/acceptance:** introduce an immutable item-level delivery-confirmation event with its own timestamp. Keep dispatched cost in an inventory-in-transit asset until the matching delivery event recognises revenue and reclassifies the cost to COGS; damaged/lost quantities remain in their separate write-off path.

Do not substitute `orders.created_at`, `paid_at`, or a newly added `completed_at` for proof of transfer of control. An order-level completion timestamp would still be insufficient for orders with multiple item-level deliveries unless the workflow guarantees the whole order transfers together.

**Decision status:** open accounting-policy gate; no report query, journal dates, migration, or user-visible profit calculation is changed in PR #44 or PR #46. The current P&L's mixed date basis remains a known limitation, not a passed accounting-control test.
