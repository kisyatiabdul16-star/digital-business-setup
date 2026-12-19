# FIFO and COGS Isolated Test Plan

**Status:** Design/test plan only — not a production migration  
**Project:** Khan Digital  
**Scope:** Inventory cost layers, partial dispatch, exception write-offs, and accounting journals.

## 1. Non-negotiable safety boundaries

- Run all positive and negative tests in an isolated Supabase project or disposable database branch with synthetic shops, products, stock locations, suppliers, cost layers, orders, and users.
- Never create test orders or stock movements in the production project.
- Do not rewrite migration history or mutate immutable ledger rows.
- Keep customer-to-merchant sale payment processing completely outside Khan Digital. No payment collection, gateway, verification, settlement, COD, refund, or customer payment status workflow is part of these tests.
- Internal supplier purchasing, supplier commitments, inventory receipts, business expenses, and merchant-side accounting are separate internal operations and may be tested independently.
- Preserve historical records; cleanup is limited to disposable test environments.

## 2. Current design risks to prove or resolve

1. The current sale cost allocation handler runs on `sale_commit` movement insertion but returns unless the parent order is already completed.
2. It currently expects committed quantity to equal the entire order-item quantity.
3. It refuses to allocate if any earlier allocation exists for that order item.
4. The current COGS journal handler expects all units for the order item to be allocated and posts one journal per item.
5. The adjustment-out write-off handler is an immediate trigger, while sale allocations are deferred in practice by the order-completion guard. A mixed good/damaged/lost dispatch could therefore observe stale FIFO layer positions if operations are not serialized in a single processor.
6. Partial fulfillment can involve multiple dispatch requests, and retries must not duplicate inventory movements, cost allocations, valuation events, or journals.

These are design constraints to address, not permission to patch live triggers.

## 3. Proposed processing contract (for design review)

A single transaction-safe cost-event processor should own valuation for sale dispatches and inventory write-offs. Before implementation, review all existing constraints, indexes, journal uniqueness rules, transfer bridges, supplier-return write-offs, and currency/location semantics.

The processor should:

- Acquire a deterministic transaction lock for the shop + location + product + variant cost stream (or another proven lock key that prevents concurrent FIFO consumption).
- Read only eligible, valued, good-unit cost positions in the matching currency and location.
- Consume cost layers deterministically in FIFO order, with a stable tie-breaker such as receipt timestamp then layer UUID.
- Persist append-only allocation/write-off events linked to the exact source movement and idempotency request.
- Reject insufficient valued stock, mixed currencies, negative remaining layer quantities, cross-location allocation, and duplicate source requests.
- Treat a retry as a read of the original committed result, not as a second stock or journal event.
- Reconcile total allocated quantity and total allocated cost against source movements and valuation-layer deltas.
- Keep all inventory balance mutations, movement writes, cost events, and accounting journal posting within one atomic transaction.

### Accounting design decision still required

The current one-journal-per-order-item snapshot model does not naturally support several independent partial dispatches. Evaluate two options before choosing:

**Option A — per-dispatch COGS:** each dispatched movement gets its own immutable COGS journal keyed to that movement/request; order-item reporting aggregates all dispatch journals. This recognizes COGS at each dispatch and naturally supports multiple batches.

**Option B — aggregate at fulfillment completion:** persist cost allocations per dispatch, but defer a single aggregate COGS journal until the order item is fully fulfilled. This requires robust handling of cancellations, damaged/lost units, incomplete orders, and a clearly defined accounting recognition point.

Do not combine these approaches or reuse the existing source uniqueness key without reviewing journal constraints and accounting policy. The selected model must have balanced debit/credit entries, immutable references, and exactly-once behavior.

## 4. Required isolated test matrix

| ID | Scenario | Expected result |
|---|---|---|
| FIFO-01 | Receive 10 units at cost 100, then 10 at cost 120; dispatch 12 | Consume 10 from first layer and 2 from second; total cost 1,240 |
| FIFO-02 | Two partial dispatches of 4 then 6 units from same order item | Total allocations equal 10; each movement is allocated once; remaining layer quantity reconciles |
| FIFO-03 | Retry the same dispatch request ID and identical payload | Return original result; no duplicate movement, allocation, or journal |
| FIFO-04 | Reuse request ID with changed quantities | Reject payload mismatch |
| FIFO-05 | Two concurrent dispatches compete for the same FIFO stock | Serialized outcome; no oversell, negative layer, or duplicate consumption |
| FIFO-06 | Dispatch quantity exceeds valued good stock | Entire transaction rejected; no partial writes |
| FIFO-07 | Matching SKU exists in two locations | Allocation only from the dispatch source location |
| FIFO-08 | Cost layers use different currencies | Reject ambiguous/mixed-currency valuation |
| FIFO-09 | Unvalued receipt layer exists alongside valued stock | Follow an explicit approved policy; never silently value from an unknown cost |
| FIFO-10 | Order is confirmed, not completed, during first partial dispatch | Cost event is recorded according to the selected accounting recognition policy; no silent skip |
| FIFO-11 | Second dispatch completes remaining quantity | Aggregate item/order reconciliation closes exactly |
| FIFO-12 | Dispatch includes good plus damaged/lost units | Good units consume sale cost; damaged/lost units use a separate approved write-off path; no double consumption |
| FIFO-13 | Write-off and sale dispatch touch the same FIFO layers concurrently | Shared lock/processor serializes consumption; layer positions remain non-negative |
| FIFO-14 | Cancel order before any dispatch | Reservation released; no sale COGS |
| FIFO-15 | Cancel order after partial dispatch | Only undispatched reservation released; dispatched quantities and their accounting remain immutable |
| FIFO-16 | Journal posting fails after valuation calculation | Entire transaction rolls back; no orphan valuation or inventory event |
| FIFO-17 | Duplicate trigger/replay attempts same source event | Exactly one allocation/write-off and one accounting effect |
| FIFO-18 | Rounding across multiple layers and dispatch batches | Sum of allocation costs equals source-layer cost consumption to currency precision |
| FIFO-19 | Supplier return and transfer write-off share affected cost layers | Existing bridges remain reconciled; no double write-off |
| FIFO-20 | Unauthenticated user attempts private ledger read/write | Denied; only intended service/owner paths can act |

## 5. Reconciliation assertions after every test

For each synthetic shop, location, SKU, variant, order item, and currency:

- `inventory_balances.on_hand_units` agrees with append-only inventory movement totals.
- `reserved_units` agrees with reservation and release movements.
- Allocated sale quantity equals eligible good sale-commit quantity, not ordered quantity by assumption.
- Write-off quantity and cost equal the approved damaged/lost/adjustment source movements.
- No cost layer has negative remaining good units or negative remaining cost.
- No movement is allocated across another shop, location, SKU, variant, or currency.
- Every COGS journal is balanced: total debits equal total credits.
- Journal totals agree with the chosen per-dispatch or aggregate accounting policy.
- No duplicate idempotency key produces a second side effect.
- No customer-sale payment data or state is created or changed.

## 6. Security and regression tests

- Confirm RLS and grants on all private cost, allocation, valuation, and fulfillment event tables.
- Verify SECURITY DEFINER functions use an empty or tightly controlled search_path and explicit authorization.
- Verify seller/manager cannot allocate stock belonging to another shop or location.
- Verify immutable event/allocation tables reject UPDATE and DELETE.
- Run the existing repository quality checks, especially inventory reservation, partial fulfillment, WhatsApp inventory reconciliation, and the no-customer-sale-payment integrity checks.
- Add database integration tests for transaction rollback and concurrency; static JavaScript contract checks alone are insufficient evidence for FIFO correctness.

## 7. Exit criteria before production

Do not approve deployment until:

1. The original/current live function, trigger, constraint, and index definitions are captured and reviewed.
2. The accounting recognition policy is explicitly chosen.
3. All required test cases pass in an isolated environment, including concurrent dispatch and retry cases.
4. A complete reconciliation report has zero unexplained differences.
5. Security tests pass for anonymous, authenticated seller, manager, and service-role contexts.
6. The forward migration is reviewed against current live definitions and does not replay historical migrations.
7. A rollback/forward-repair plan is documented for the new schema objects.
8. The customer-sale-payment exclusion is verified by regression tests.

## 8. Current progress

This plan is a design artifact only. It does not create test fixtures, alter schema, write inventory movements, or change any production data. The next engineering task is to export and review the exact current constraints/indexes and the full definitions of the sale allocation, adjustment write-off, and COGS journal functions before implementing a test harness.

## 9. Additional live-definition review (read-only, 2026-12-19)

The following observations were captured from the current live Supabase project definitions. They are code-review findings, not successful end-to-end accounting tests.

### Trigger timing and partial-dispatch gap

- `inventory_movements_capture_sale_cost_allocations` is a constraint trigger declared `DEFERRABLE INITIALLY DEFERRED`. The allocation function is therefore evaluated at transaction end, not immediately after each inserted sale movement.
- At evaluation time, the function requires the order status to be `completed` and requires the sum of all sale-commit quantities for the order item to equal the full ordered quantity.
- The current reservation finalizer releases the undispatched remainder when fulfillment events exist. Therefore, an order completed after partial fulfillment can correctly release its remainder but leave total sale-commit quantity below ordered quantity. The current allocation function then returns without allocating the already-dispatched good units.
- The COGS journal trigger is on the order-item cost snapshot update and requires full item quantity allocated and committed. This is incompatible with partial dispatch unless the accounting model is redesigned.

### Sale/write-off ordering hazard

- The generic adjustment-out cost write-off trigger is a regular immediate AFTER INSERT trigger.
- Sale allocation is deferred until transaction end, while adjustment-out valuation is processed immediately. If sale and write-off movements for the same SKU/location are created in one transaction, the write-off handler can inspect FIFO layer positions before the deferred sale allocation has consumed its portion.
- Both paths use the same advisory lock key for shop/location/product/variant, but that does not by itself solve the timing/ordering problem inside a single transaction.

### Silent valuation shortfall risk

- The generic adjustment-out write-off function currently returns the inserted movement without recording a cost write-off when there are zero/multiple currencies, any unvalued eligible position, or insufficient valued good units.
- This means inventory movement creation may succeed while cost valuation is skipped. A future processor should fail the entire transaction or create a durable explicit unvalued-exception record; it must not silently treat the write-off as fully costed.

### Existing idempotency and journal constraints

- Sale allocation has unique indexes on `(inventory_movement_id, cost_source_layer_id)` and `(shop_id, request_id)`.
- Valuation events have unique indexes on `(shop_id, request_id)` and `(cost_source_layer_id, source_table, source_id, event_type)`.
- Journal entries have unique `(shop_id, request_id)`, and partial unique source indexes for `sale_cogs` and `inventory_writeoff` keyed by `(shop_id, source_type, source_id)`.
- The current source key `sale_cogs + order_item_id` enforces one COGS journal per order item. Per-dispatch COGS would require a carefully reviewed source identity and corresponding uniqueness/index strategy, not merely changing the trigger.
- The journal header and line balance checks are deferred initially deferred, so tests must validate the complete transaction at commit.

### Updated implementation direction

Do not patch the current trigger in place yet. In an isolated branch, first test a redesigned processor that serializes all cost-consuming events for the same inventory stream and records each sale/write-off event exactly once. The processor must explicitly define what happens when stock quantity is committed but its cost is unvalued or insufficient. The accounting recognition policy (per dispatch versus final completion) remains an explicit decision and must be tested against cancellation after partial dispatch.

No production rows, functions, triggers, indexes, migrations, or Edge Functions were changed during this read-only review.
