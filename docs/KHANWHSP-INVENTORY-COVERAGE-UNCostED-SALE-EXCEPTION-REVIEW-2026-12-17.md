# Khan WhatsApp V1 — Inventory Coverage and Uncosted Sale Exception Review
Date: 2026-12-17
Repository: `kisyatiabdul16-star/digital-business-setup`
Supabase project: `mrtfagryspzupulbutra`

## Scope
Read-only review of existing inventory valuation coverage reconciliation, order-item cost summary, order status/payment state, sale movement attribution, and inventory balance vs movement-ledger reconciliation. No migrations, production data changes, or test transactions were performed.

## Findings
### 1. Existing inventory coverage view is SKU/location-level only
`private.inventory_cost_coverage_reconciliation` compares physical stock balances against valued and uncosted cost-source positions. It reports:
- `negative_cost_position`
- `cost_source_without_physical_stock`
- `physical_stock_without_cost_source`
- `quantity_mismatch`
- `cost_confirmation_required`
- `reconciled`

It does not join orders or order items, so it cannot identify a completed paid order item that has a sale movement but no cost allocation/snapshot/COGS.

### 2. Existing order-item cost summary is allocation-only
`private.order_item_cost_summary` groups rows from `private.inventory_cost_source_sale_allocations`. It reports allocated quantity, total COGS, weighted unit cost, currency, source-layer count and allocation status. An order item with zero allocation rows is absent entirely, rather than represented as an exception.

### 3. Production inventory ledger reconciliation
The read-only balance-to-movement check returned:
- balance rows: 0
- on-hand ledger mismatches: 0
- reserved ledger mismatches: 0
- blocked ledger mismatches: 0
- available formula mismatches: 0
- linked movements: 0

These zero counts mean there is no live inventory data to exercise this reconciliation; they do not constitute a successful live stock transaction test.

### 4. Reservation exception check
Outstanding order reservations attached to missing orders or orders already completed/cancelled: 0.

### 5. Historical order state
The current production dataset contains one historical completed/unpaid order item and one cancelled/unpaid order item. Neither has a sale_commit movement, cost allocation, or cost snapshot. The completed/unpaid record is not verified revenue and was not changed.

## Important gap
There is no dedicated order-item exception reconciliation view in the inspected catalog that lists all completed + paid order items and classifies:
- missing sale_commit movement,
- sale movement quantity mismatch,
- missing cost allocation,
- partial allocation,
- missing/uncosted cost snapshot,
- missing posted COGS journal,
- currency or amount mismatch.

The existing non-blocking sale allocation function intentionally skips cost capture if stock valuation is incomplete. Without an order-level exception report, such sales may not be visible in the SKU coverage view or allocation-only summary.

## Recommendation requiring approval
Before adding any schema or WhatsApp menu change, agree whether the merchant should see these as a pending cost-confirmation exception while the sale is allowed to proceed. No change is made in this review.

## Test status
No live inventory balances, movements, sale allocations, cost snapshots, paid completed orders, or posted COGS journals existed at the time of review. End-to-end behavior remains unverified in an isolated test environment.
