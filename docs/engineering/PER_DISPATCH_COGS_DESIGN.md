# Per-dispatch COGS — selected accounting design

**Status:** Design specification for isolated implementation and tests only  
**Decision:** Option A — recognize COGS separately for each successfully committed good-unit dispatch  
**Production safety:** No production migration, DDL, DML, ledger writes, or function replacement is authorized by this document.

## 1. Accounting contract

1. A dispatch is the accounting recognition unit. A committed dispatch of good units recognizes COGS for those units in that dispatch transaction.
2. Damaged and lost units are not sale COGS. They follow the separate inventory write-off valuation and expense path.
3. Undispatched reservations are not COGS. Cancellation releases only the undispatched reservation; already dispatched units and their posted COGS remain immutable.
4. A dispatch is successful only when its inventory movement, FIFO allocations, valuation deltas, COGS journal header and lines, and all reconciliation assertions commit atomically.
5. If any required unit lacks a confirmed valued FIFO cost in the correct shop, location, product, variant and currency, reject the complete dispatch transaction. Do not silently omit valuation or create a guessed cost.
6. Customer-to-merchant payment collection, gateways, verification, settlement, COD, refunds and customer payment status remain out of scope.

## 2. Source identity and exactly-once keys

- Canonical COGS source: `source_type = 'sale_dispatch_cogs'`, `source_id = dispatch_id`.
- The dispatch ID must be a stable immutable UUID created by the fulfillment/dispatch domain and shared by all movement and valuation records for that dispatch.
- Every sale allocation must reference both `dispatch_id` and its exact `inventory_movement_id`; do not infer a dispatch by grouping all movements on `order_item_id`.
- Use a unique journal source constraint on `(shop_id, source_type, source_id)` for this source type.
- Use unique idempotency constraints for the dispatch request and each allocation/event request. A repeated request with the same canonical payload returns the original committed result; the same request ID with a different payload fails.
- Allocation uniqueness must prevent the same movement/layer pair from being allocated twice. Also enforce that total allocations for a movement never exceed its good sale quantity.
- Do not repurpose the existing `sale_cogs + order_item_id` source key. Preserve historical journal rows and their existing uniqueness semantics.

## 3. Transaction processor

A single database-owned transaction processor should orchestrate all cost-consuming events for a cost stream.

### 3.1 Locking and FIFO selection

- Acquire a deterministic transaction-scoped advisory lock for `shop + location + product + variant` before reading eligible layer positions.
- Sale dispatches and inventory write-offs that consume the same cost stream must use the same lock and processor ordering.
- Select only positive remaining good units whose position and valuation statuses are confirmed/valued and whose currency matches the shop/order currency.
- FIFO ordering is receipt `created_at`, then immutable layer UUID as a deterministic tie-breaker.
- Preflight the full requested quantity and currency/valuation eligibility before any durable stock/cost write.
- Never source cost from another shop, location, product, variant or currency.

### 3.2 Dispatch posting

Within one transaction:

1. Validate authenticated actor/fulfillment permission and dispatch state.
2. Resolve stable dispatch ID and canonical request payload; return the prior result for an identical committed retry.
3. Lock the cost stream.
4. Validate the movement quantity and exact order-item/dispatch relationship.
5. Preflight enough confirmed valued good units.
6. Commit the good-unit inventory movement and reservation decrement.
7. Consume FIFO layers and append immutable sale allocation/valuation events linked to dispatch and movement.
8. Verify allocated quantity equals the dispatch good quantity and valuation deltas equal the consumed layer-cost deltas.
9. Create one balanced journal: debit COGS expense, credit inventory asset, both in the dispatch currency.
10. Verify journal source uniqueness, exact amount, and deferred balance constraints.
11. Persist the dispatch result and commit.

A failure at any step must roll back all writes in this transaction. The retry must not create a second movement, allocation, valuation event or journal.

### 3.3 Damaged/lost and mixed dispatch

- Good units use the sale-dispatch COGS path.
- Damaged/lost units use a separate write-off valuation source and journal, never the sale COGS source.
- For a mixed dispatch, all sale and write-off consumption for the same cost stream is serialized under the same lock and processed in a deterministic sequence within the transaction.
- If either valuation cannot be fully determined, reject the entire mixed dispatch rather than committing only one side.
- Do not allow the current immediate adjustment-out trigger to consume stale FIFO positions while sale allocations are still deferred. The new processor must replace that split timing model in the isolated implementation.

## 4. Historical compatibility

- Do not rewrite immutable historical inventory movements, allocations, valuation events or posted journals.
- Keep existing `sale_cogs` journal rows keyed to historical order items readable and reportable.
- New dispatch COGS rows use the new dispatch source type and dispatch ID.
- Order-item and order reporting aggregate historical item-level COGS plus new dispatch-level COGS without double counting.
- The old order-item snapshot trigger must not generate a second COGS journal for dispatches already recognized under the new source. Compatibility logic must be tested before any production rollout.
- No backfill is required for old rows merely to adopt the new policy; any historical correction would require a separate approved accounting exercise.

## 5. Required isolated SQL integration tests

Tests run only on a disposable PostgreSQL/Supabase clone with synthetic users, shops, products, locations, orders, reservations and cost layers. Each test uses rollback/fixture isolation and asserts state after transaction commit.

| ID | Scenario | Required assertion |
|---|---|---|
| PDCOGS-01 | One dispatch, one FIFO layer | One movement, exact allocation, one balanced journal |
| PDCOGS-02 | FIFO split across layers | Stable FIFO order; exact aggregate cost |
| PDCOGS-03 | Two partial dispatches for one item | Two journals keyed by distinct dispatch IDs; allocations sum to good dispatched quantity |
| PDCOGS-04 | Same dispatch request, same payload retry | Original result returned; no additional side effects |
| PDCOGS-05 | Same request ID, changed payload | Reject with no side effects |
| PDCOGS-06 | Concurrent dispatches against same layer | Serialized consumption; no oversell, negative position or duplicate allocation |
| PDCOGS-07 | Insufficient valued units | Whole dispatch rejected; no movement, reservation decrement, allocation or journal |
| PDCOGS-08 | Unvalued layer mixed with valued units | Explicit fail-closed behavior; no partial valuation |
| PDCOGS-09 | Currency mismatch/mixed currencies | Reject; no FX inference |
| PDCOGS-10 | Same SKU in two locations | Allocation remains in dispatch source location |
| PDCOGS-11 | Order remains confirmed after partial dispatch | Dispatch COGS posts immediately; no dependency on order completed |
| PDCOGS-12 | Cancel after partial dispatch | Posted dispatch COGS remains immutable; only undispatched reservation is released |
| PDCOGS-13 | Good + damaged + lost in one dispatch | Sale COGS and write-off amounts are distinct, exhaustive and non-overlapping |
| PDCOGS-14 | Sale and write-off consume same cost stream | Shared lock and deterministic order; no double consumption |
| PDCOGS-15 | Journal insertion/balance failure | Entire transaction rolls back, including movement and valuation |
| PDCOGS-16 | Duplicate trigger/replay | Exactly one journal and one allocation set per dispatch |
| PDCOGS-17 | Multi-layer rounding across batches | Sum of posted COGS equals total consumed layer cost to currency precision |
| PDCOGS-18 | Variant product | Correct variant-only FIFO positions |
| PDCOGS-19 | Cross-shop/unauthorized actor | Denied without side effects |
| PDCOGS-20 | Legacy order-item COGS | Historical rows remain readable; no duplicate journal after new path is enabled |
| PDCOGS-21 | Supplier return / transfer bridge regression | Existing cost bridges remain reconciled; no duplicate write-off |
| PDCOGS-22 | Deferred constraints at commit | Journal is balanced and source uniqueness holds at transaction commit |

## 6. Reconciliation invariants

After every isolated scenario:

- Movement good quantity equals sum of sale allocations for that movement.
- Each dispatch has at most one posted COGS journal.
- Dispatch journal debit equals credit and equals dispatch allocation total cost.
- Aggregate item COGS equals the sum of its legacy item-level journal (if any) plus new dispatch journals, without overlapping source quantities.
- Cost layer remaining good units and remaining cost never become negative.
- Cost layer quantity/cost deltas reconcile to all sale and write-off events.
- Reservation balances equal reserve less dispatch/release movements.
- Inventory on-hand and reserved balances reconcile with append-only movements.
- No cross-shop/location/SKU/variant/currency allocation exists.
- Every idempotency replay has zero additional side effects.
- No customer-sale-payment tables or states are touched.

## 7. Migration design requirements — not executable yet

A future forward-only migration must be drafted only after the isolated processor and tests exist. It must:

- Add explicit dispatch identity to the appropriate fulfillment/movement/allocation records using nullable/backward-compatible staging where required.
- Add new dispatch-source journal uniqueness without altering or deleting legacy journal rows.
- Introduce the processor and route all new sale/write-off cost consumption through it.
- Prevent old deferred order-item allocation and snapshot triggers from double-processing new dispatches.
- Preserve immutable ledger behavior, grants, RLS, empty/tight `search_path`, explicit authorization and SECURITY DEFINER ownership.
- Include preflight checks for legacy partial allocations and unresolved/unvalued positions.
- Include a forward-repair plan and a rollback strategy that never deletes or mutates posted ledger history. Rollback may disable new writes only if doing so cannot strand an in-flight dispatch.

No production deployment is permitted until migration review, isolated tests, concurrency tests, security checks and full reconciliation all pass, followed by a separate explicit production approval.

## 8. Current evidence and remaining work

- The current live definitions show the existing sale allocator waits for order status `completed` and full order-item quantity.
- The current COGS journal is triggered by the order-item cost snapshot and is keyed to the order item.
- The adjustment-out write-off trigger is immediate while sale allocation is deferred; mixed events can observe different FIFO timing.
- Existing indexes enforce allocation and journal uniqueness but do not establish per-dispatch COGS identity.
- These are read-only code-review findings, not proof of a working per-dispatch implementation.

**Next implementation gate:** build the disposable-database SQL fixture and processor implementation on a non-production branch; run PDCOGS-01 through PDCOGS-22; inspect job logs and reconciliation output; only then prepare a migration proposal. This document itself does not execute or alter any database object.
