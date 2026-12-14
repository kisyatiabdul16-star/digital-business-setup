# KhanWHSP smart reorder: incoming purchase orders

The WhatsApp `REORDER` command now accounts for both current available inventory and quantities already ordered from suppliers but not yet received.

## Calculation

- Demand is calculated from paid, non-cancelled order items over the selected 7–90 day lookback.
- Incoming quantity counts only purchase orders in `submitted` or `partially_received` state.
- Remaining incoming units are `quantity_ordered - quantity_received`.
- Suggested reorder quantity is the target-cover demand minus available stock and outstanding incoming units, floored at zero.
- The forecast is read-only. It does not create purchase orders, change inventory, contact suppliers, or make payments.

## Why this matters

If a merchant has 4 units available and 20 more already submitted to a supplier, the forecast must not recommend ordering those same 20 units again. The result now exposes `incoming_units`, `open_purchase_orders`, `net_available_after_incoming`, and the adjusted `suggested_reorder_units`.

## Limitations

The forecast is an estimate based on historical paid sales. It does not yet infer supplier delivery lead times or seasonal demand. Products without tracking enabled or paid sales history are not assigned a depletion estimate.
