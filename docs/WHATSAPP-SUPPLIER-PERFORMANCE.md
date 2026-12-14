# KhanWHSP supplier performance intelligence

The read-only RPC `public.whatsapp_supplier_performance_snapshot(shop_id)` summarizes supplier purchase history from submitted purchase orders and recorded goods receipts.

## Metrics
- Purchase order count, completed and open order counts.
- Ordered, received and outstanding units.
- Fill rate: received units divided by ordered units.
- Average time from PO submission to first goods receipt.
- Average time from PO submission to full receipt.
- Most recent PO submission timestamp.

The implementation aggregates purchase-order items and receipt records separately before joining them. This avoids inflating ordered/received totals when one PO has multiple partial receipts.

## Evidence limitations
The current schema does not store a supplier-promised delivery date, so the feature does not score promised-date reliability. It also does not record damaged/defective supplier inspection outcomes, so it does not infer product quality. It reports only metrics supported by recorded PO and receipt timestamps.

The RPC is read-only and service-role-only. It does not message suppliers, modify purchase orders, change inventory, or issue payments. No customer contact data or supplier phone numbers are returned.

## Current data status
The current test shop has no supplier records or goods receipts, so the live snapshot returns an empty supplier list. Real supplier scores will appear after merchants record purchase orders and receive goods.
