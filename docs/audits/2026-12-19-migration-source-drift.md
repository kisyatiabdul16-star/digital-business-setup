# Supabase Migration Source Drift Audit

**Date:** 2026-12-19  
**Repository:** `kisyatiabdul16-star/digital-business-setup`  
**Database project:** `mrtfagryspzupulbutra`  
**Scope:** Read-only comparison of Supabase migration history against `supabase/migrations` on GitHub `main`.

## Executive result

The database reports **277 applied migration records**. The repository currently contains **185 SQL migration files**.

Comparing migration names (not timestamps, because repository filenames have been renumbered) gives:

- **178** names present in both places.
- **99** database migration names absent from the repository.
- **11** repository migration names absent from the database migration history.
- **45** of the database-only names relate to inventory costing, FIFO, valuation, COGS, write-offs, or cost-table security.

This is migration-source drift, not proof that all 99 changes are absent from the live database. The live database has applied records and working objects for many of them. Do not replay or fabricate historical migrations to make the counts match.

## Missing database migration sources: costing / FIFO group

| Database version | Migration name |
|---|---|
| 20261216061147 | supplier_invoice_landed_cost_allocation |
| 20261216061540 | variant_cost_valuation_profit_intelligence |
| 20261216061804 | include_base_invoice_costs_in_valuation |
| 20261217065107 | harden_supplier_invoice_item_and_landed_cost_replay_locking |
| 20261217085159 | inventory_receipt_cost_layer_foundation |
| 20261217085304 | inventory_invoice_landed_cost_confirmation |
| 20261217121349 | inventory_receipt_cost_valuation_views |
| 20261217121518 | inventory_moving_average_sale_cost_foundation |
| 20261217122326 | inventory_transfer_cost_bridge_foundation |
| 20261217122501 | inventory_transfer_cost_reconciliation_views |
| 20261217122521 | inventory_transfer_cost_event_validation |
| 20261217122549 | inventory_cost_layer_location_positions |
| 20261217122605 | inventory_cost_position_by_sku |
| 20261217122614 | inventory_transfer_cost_reconciliation_currency_fix |
| 20261217122947 | unified_inventory_cost_source_ledger_foundation |
| 20261217123023 | unified_inventory_transfer_in_cost_source_bridge |
| 20261217123410 | inventory_cost_source_manual_valuation_rpc |
| 20261217123429 | inventory_cost_source_unified_positions |
| 20261217123511 | inventory_cost_coverage_reconciliation |
| 20261217123530 | inventory_cost_source_capture_manual_receive_fix |
| 20261217123801 | order_item_cost_snapshot_and_unified_sale_allocations |
| 20261217123830 | inventory_sale_cost_allocation_validation_and_summary |
| 20261217134402 | wire_unified_transfer_dispatch_cost_capture |
| 20261217135423 | wire_unified_transfer_receipt_and_loss_cost_capture |
| 20261217135622 | automatic_verified_sale_cost_allocation_and_snapshot |
| 20261217135727 | sale_cost_snapshot_precision_and_safe_average |
| 20261217135845 | transfer_cost_reconciliation_amount_audit |
| 20261217135930 | transfer_receipt_cost_cumulative_rounding |
| 20261217140006 | automatic_verified_sale_cogs_journal_posting |
| 20261217140131 | finance_profit_and_loss_revenue_cogs_report |
| 20261217142513 | sale_cost_allocation_exact_layer_rounding |
| 20261217142639 | inventory_cost_fifo_currency_safety_guards |
| 20261217142707 | inventory_cost_fifo_multilocation_currency_guard |
| 20261217161134 | supplier_return_cost_writeoff_ledger_bridge |
| 20261217161348 | inventory_adjustment_out_cost_writeoff_fifo |
| 20261217161431 | inventory_adjustment_writeoff_finance_journal |
| 20261217161452 | finance_pnl_inventory_writeoff_expense |
| 20261217161725 | supplier_replacement_receipt_cost_bridge |
| 20261217161739 | supplier_replacement_cost_layer_uuid_aggregate_fix |
| 20261217161816 | supplier_replacement_cost_reconciliation_view |
| 20261217161848 | supplier_replacement_cost_bridge_movement_integrity |
| 20261217162335 | supplier_invoice_cost_and_journal_reconciliation_refinement |
| 20261217162800 | supplier_invoice_landed_cost_variance_reconciliation |
| 20261217162907 | inventory_costing_foreign_key_index_coverage |
| 20261218085053 | enable_rls_on_private_cost_and_internal_event_tables |

## Runtime observations (read-only)

- The current `private.capture_inventory_sale_cost_allocations()` handler returns without allocating when the order is not `completed`.
- It also waits until sale-commit movement quantity equals the entire order-item quantity, and it refuses to proceed if any allocation already exists for that item.
- The COGS journal trigger expects the full item quantity to have been allocated and posts one journal entry per order item.
- This shape is not yet compatible with multiple independent partial-dispatch batches without a deliberate redesign.
- Current live counts observed during this audit: 0 order sale-commit movements, 0 sale allocations, 0 valued order-item snapshots, and 0 sale-COGS journals. Therefore there is no live sale allocation fixture with which to prove the edge case yet.

## Safe recovery plan

1. **Preserve history:** do not rewrite the existing Supabase migration history and do not rename old migration files to imply their SQL is recovered.
2. **Recover evidence:** search repository branches, commit history, local project backups, and prior exported migration bundles for the original SQL.
3. **Snapshot current definitions:** export the live definitions of relevant functions, triggers, views, policies, indexes, constraints, and table shapes. Label these as current-state snapshots, not original historical migrations.
4. **Reconcile source:** produce a reviewed, ordered source bundle and document any migration whose exact original SQL cannot be recovered.
5. **Design FIFO/COGS safely:** choose a transaction-safe approach for multiple partial dispatches, damaged/lost write-offs, per-location FIFO, currency guards, and a single balanced accounting outcome. Do not patch only the current trigger.
6. **Test away from production:** create an isolated test project/branch with known cost layers and test full dispatch, multiple partial dispatches, cancellation, damaged/lost exceptions, idempotent retries, multi-location stock, and currency mismatch.
7. **Deploy only after evidence:** run reconciliation and security checks, then apply one reviewed forward migration. Never use production data as a test fixture.

## Business/payment boundary

This audit does not authorize customer-sale payment processing. Khan Digital must not receive, hold, transfer, settle, verify, collect, intermediate, or confirm customer-to-merchant sale payments. Merchant and customer arrange payment directly outside Khan Digital. Supplier purchasing, internal expenses, payroll, and merchant-side bookkeeping remain separate internal business operations.

## Change status

This document is an audit artifact only. No production schema, data, migration history, Edge Function, or live order was changed by this audit.


## Additional trigger and ledger verification

A second read-only inspection confirmed the active trigger wiring:

- Sale cost allocation is invoked by an `AFTER INSERT` trigger on `private.inventory_movements` for the allocation handler.
- The handler's completed-order condition means an insert made while an order is merely confirmed exits without allocation.
- The order completion trigger handles reservation finalization; there is no corresponding sale-cost allocation trigger on order status completion in the inspected trigger list.
- The COGS journal trigger runs after an order-item cost snapshot update and requires full item quantity allocation and full sale-commit quantity.
- Sale allocations, valuation events, cost source layers, and inventory movements are protected by immutable/no-update-delete triggers where inspected.

A fresh aggregate query returned zero for sale-commit movements, sale allocation rows, valued order-item snapshots, sale-COGS journal entries, and completed tracked items without a cost snapshot. This is consistent with an absence of live sales fixtures, not a successful end-to-end costing test.

## Repository branch artifact

This audit was committed on the isolated branch `audit/migration-source-recovery`. It has not been merged into `main` and does not trigger a production deployment.
