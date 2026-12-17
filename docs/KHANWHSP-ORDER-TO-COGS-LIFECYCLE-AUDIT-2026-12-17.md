# Khan WhatsApp V1 — Order-to-COGS Lifecycle Audit
Date: 2026-12-17
Project: `mrtfagryspzupulbutra`
Repository: `kisyatiabdul16-star/digital-business-setup`

## Scope
Read-only inspection of the existing order, payment-verification, inventory reservation/finalization, sale-cost allocation, item cost snapshot, and COGS journal triggers. No production rows were inserted or changed. No paid Supabase branch was created.

## Confirmed controls
- `orders_guard_completion_requires_verified_payment` runs BEFORE updates to order status/payment status when transitioning into completed. It rejects completion unless the new payment_status is paid.
- `orders_guard_paid_requires_verified_intent` runs BEFORE INSERT OR UPDATE when payment_status is paid. It requires a matching verified payment intent for the same order/shop, a non-null verified_at, and exact amount/currency match.
- `orders_finalize_inventory_reservation` runs AFTER order status updates. On completion it commits outstanding reservations; on cancellation it releases them. It carries order_item_id onto the resulting inventory movement.
- `inventory_movements_capture_sale_cost_allocations` is a DEFERRABLE INITIALLY DEFERRED constraint trigger. It processes order sale_commit movements only when the order is completed and paid, item identity matches, all movement quantities match the order item, all required stock cost positions are fully valued in the order currency, and allocations can be completed.
- When all item quantity is allocated, the sale allocator writes an immutable cost snapshot to the order item.
- `order_items_post_cogs_journal` posts a balanced COGS journal only after the first cost snapshot is written, and only if the order remains completed+paid, exactly one matching verified payment intent exists, sale movement quantity matches, and every sale movement is fully allocated. It debits COGS and credits Inventory. A unique source index supports idempotency.
- The sale allocator and COGS poster use SECURITY DEFINER with an empty search_path. Existing trigger wiring is active.

## Current production data observed
- Orders: 2.
- Completed + paid orders: 0.
- Completed + unpaid orders: 1.
- Paid orders without a matching verified payment intent: 0.
- Order items: 2; cost snapshots: 0.
- Unified sale cost allocations: 0.
- Posted sale COGS journals: 0.
- No current real paid sale exists to validate the full live transaction path.

## Historical exception — do not silently mutate
Order `KM-20261212-D163A645` is completed but unpaid. It has no paid_at, no reservation movement, no sale_commit movement, no cost allocation, and no item cost snapshot. This is a historical record predating/independent of the current transition guards; current triggers do not retroactively rewrite old rows.
The cancelled order `KM-20261212-52FE6857` is unpaid and has no reservation, sale_commit, or cost allocation, consistent with no stock reservation being recorded for that row.
No repair or status change was made. The historical completed/unpaid record needs an explicit business decision before any correction.

## Conclusion
The current forward path is logically guarded in the inspected functions and trigger definitions, but it is not live end-to-end proven because there are no paid completed sales, no cost allocations, and no COGS journals. The single historical completed/unpaid order is an exception to reconcile separately. Do not label the lifecycle production-validated yet.

## Remaining verification before claiming end-to-end PASS
1. Decide how to handle the historical completed/unpaid order without inventing payment or stock movements.
2. Obtain an approved no-cost test environment or explicitly authorize a paid Supabase branch before attempting transactional integration tests. Do not use fake test sales in production.
3. Test one fully valued purchase receipt through verified sale, item snapshot, COGS journal, and reconciliation in an isolated environment.
4. Separately test unvalued inventory behavior, partial stock across locations, cancellation/release, retry/idempotency, and concurrency.
5. Continue separate policy decisions for customer returns/refund COGS reversal and financial statement period basis; these are not implemented by this lifecycle audit.
