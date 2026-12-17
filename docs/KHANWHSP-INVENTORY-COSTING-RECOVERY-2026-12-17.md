# Khan WhatsApp V1 — Inventory Costing Recovery Checkpoint
**Date:** 2026-12-17  
**Project:** Supabase `mrtfagryspzupulbutra`  
**Repository:** `kisyatiabdul16-star/digital-business-setup`

## Purpose
Record the verified state of the existing inventory-costing and finance work while recovering a reliable database migration history. This document is an audit checkpoint, **not** a replayable database backup or migration.

## Production data check
The following counts were read directly from the production database during this checkpoint:

| Object | Rows |
|---|---:|
| Purchase receipts | 0 |
| Inventory movements | 0 |
| Legacy receipt cost layers | 0 |
| Unified inventory cost source layers | 0 |
| Cost valuation events | 0 |
| Unified sale cost allocations | 0 |
| Transfer cost events | 0 |
| Receipt cost-layer events (invoice/landed-cost events) | 0 |
| Posted sale COGS journals | 0 |

No synthetic stock, supplier, sale, or finance transactions were inserted. Because the relevant production tables are empty, live transaction behavior is **not yet proven**.

## Trigger wiring verified
The following enabled triggers were inspected in PostgreSQL:

- `inventory_movements_capture_cost_source` — captures opening, adjustment-in, purchase receipt, and supplier replacement cost sources.
- `inventory_transfer_dispatch_cost_capture` — captures transfer dispatch cost.
- `inventory_transfer_receipt_cost_capture` — deferred receipt/loss cost allocation.
- `inventory_movements_capture_sale_cost_allocations` — deferred sale cost allocation.
- `inventory_movements_capture_adjustment_out_cost_writeoff` — adjustment-out cost writeoff.
- `inventory_movements_capture_supplier_return_cost_writeoff` — supplier-return cost writeoff.
- `order_items_post_cogs_journal` — posts COGS when an order-item cost snapshot is first populated.

The sale allocation and transfer receipt cost triggers are enabled and DEFERRABLE INITIALLY DEFERRED. The COGS journal trigger is enabled and fires after update of `order_items.unit_cost_snapshot`.

## Function security inspection
Six internal costing functions were inspected: source-layer capture, transfer receipt allocation, sale cost allocation, COGS journal posting, adjustment-out writeoff, and supplier-return writeoff. All are SECURITY DEFINER with an empty search_path; direct EXECUTE is denied to anon and authenticated.

Four public seller/variant SECURITY DEFINER functions remain executable by authenticated users. Inspection confirmed empty search_path and auth.uid() checks in their definitions; their authenticated access is retained because they are existing seller operations. They are not callable by anon.

## Supabase issue checks
- Critical security issues: 0 reported.
- Performance warnings: 0 reported.
- Health warnings: 0 reported.
- Security warnings: leaked-password protection is disabled; four authenticated seller/variant SECURITY DEFINER functions are flagged by the linter for review.
- Nine private tables have RLS disabled. A direct privilege check found no table privileges for anon/authenticated/PUBLIC on those tables. Authenticated has schema USAGE, but no direct table grants. Do not enable RLS blindly: first define and test the required service-role/function access model.

## Migration history drift
Latest comparison of Supabase migration history and repository files:

- Supabase migration rows: 262
- GitHub migration files: 174
- Exact version matches: 81
- Supabase versions without an exact matching repository filename/version: 181
- GitHub migration files without an exact matching Supabase version: 93
- Shared migration names with different timestamps: 165
- Latest Supabase migration: `20261217163247_finance_pnl_use_gross_payroll_expense`
- Latest GitHub migration file: `20261216153000_variant_multi_line_purchase_orders.sql`

Do not rename old migration files or replay guessed SQL. Matching names with different timestamps are not exact migration identity. The current repository does not yet represent a reliable one-to-one replay history for production.

## Existing implementation boundaries and gaps
The database contains the current costing foundations and trigger wiring for receipt valuation, invoice/landed-cost adjustments, unified source layers, transfer cost allocation, sale allocations, cost snapshots, writeoffs, and sale COGS journals.

Still unproven or incomplete:
1. End-to-end receiving → invoice confirmation → landed cost → sale → COGS transaction test.
2. Transfer dispatch/partial receipt/damage/loss runtime test with real test data in an isolated environment.
3. Supplier replacement/return cost bridge runtime test.
4. FX conversion and multi-currency cost allocation are not proven.
5. Refund/returned-goods COGS reversal policy and implementation remain unresolved.
6. Supplier invoice/AP journal finalization and supplier credit-note accounting treatment remain unresolved.
7. Migration recovery: obtain an authoritative schema/migration export and reconcile it against repository history before claiming a restorable backup.

## Safety rule
Do not mutate historical orders or invent supplier/credit-note/refund accounting policy. Do not create fake production transactions. Run lifecycle tests in an isolated test environment and reconcile all stock, cost, and journal effects before release.
