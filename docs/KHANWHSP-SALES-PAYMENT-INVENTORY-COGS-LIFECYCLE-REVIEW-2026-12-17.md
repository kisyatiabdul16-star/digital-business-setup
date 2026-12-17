# Khan WhatsApp V1 — Sales, Payment, Inventory and COGS Lifecycle Review
Date: 2026-12-17
Project: Supabase `mrtfagryspzupulbutra`
Repository: `kisyatiabdul16-star/digital-business-setup`

## Scope
Read-only review of the existing database functions and triggers that connect order reservation, payment verification, order completion, sale inventory movements, cost-source allocation, item cost snapshots, and COGS journal posting. No schema changes, production transactions, test orders, or inventory mutations were made.

## Confirmed control sequence
1. When an order item is inserted for a pending order with inventory tracking enabled, `private.reserve_inventory_for_order_item()` reserves available stock across active locations. Reservation movements preserve `order_item_id`.
2. The payment result function `public.whatsapp_record_order_payment_result(...)` only marks an order paid after a matching AzamPay payment intent is verified, with exact amount/currency and provider transaction reference checks. The payment guard independently requires a matching verified intent for any order row marked paid.
3. Both seller and WhatsApp manager order-status paths require payment status paid before moving a confirmed order to completed.
4. The completion guard independently rejects completion unless the new payment status is paid.
5. On order status transition to completed, `private.finalize_order_inventory_reservation()` commits outstanding reservations by reducing on-hand and reserved quantities, and inserts immutable `sale_commit` movements carrying `order_item_id`.
6. A deferred constraint trigger on inventory movements runs `private.capture_inventory_sale_cost_allocations()` at transaction end. It checks completed + paid order state, item identity, total committed quantity, one matching currency, fully valued cost coverage, and FIFO source-layer availability before creating immutable sale allocations.
7. When all item quantity is allocated, the function fills the order-item cost snapshot. The `order_items_post_cogs_journal` trigger then verifies the paid/completed order, exactly one matching verified payment intent, full allocation/movement quantity, and matching snapshot total before posting debit COGS / credit Inventory.

## Safety and integrity observations
- Order completion is guarded at both RPC and database-trigger levels.
- Paid status is guarded against a missing/mismatched verified payment intent.
- Sale movements preserve order-item attribution, allowing item-level cost reconciliation.
- Sale allocations and order-item cost snapshots are protected against mutation after capture.
- COGS posting is idempotent by sale item source and uses the existing double-entry journal path.
- The sale allocation path deliberately returns without blocking the sale if cost coverage is missing, mixed-currency, or unvalued. In those cases, no item cost snapshot and no COGS journal are created by this path. This is operationally non-blocking but means an additional exception/reconciliation workflow is needed to ensure such sales are later costed and reported rather than silently omitted from COGS.

## Live-data limitation
At review time, production counts were all zero:
- sale_commit movements: 0
- sale cost allocations: 0
- order-item cost summary rows: 0
- costed order items: 0
- posted sale COGS journals: 0
- completed + paid orders: 0

Therefore, the static function/trigger chain is present and logically ordered, but no real transaction has exercised the full lifecycle in this project. It is not accurate to mark end-to-end lifecycle testing as passed.

## Outstanding validation
- Obtain an approved isolated test environment (a Supabase branch has a recurring cost and was not created).
- Run one fully valued receipt → verified payment → completed sale → cost allocation → COGS posting test, then cancellation/release and concurrency/idempotency tests.
- Add/confirm an exception reconciliation for completed paid order items that have sale movements but no cost snapshot/COGS because source cost is missing or unvalued.
- Confirm how unvalued sales should be surfaced to the merchant/accounting workflow. Do not silently change the existing non-blocking sale policy without approval.

## Change log
Read-only review only. No production schema, data, functions, triggers, or settings were changed.
