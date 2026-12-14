# KhanWHSP supplier delivery commitments and goods quality inspection

## WhatsApp commands

Owners and managers can use these commands in the connected shop's WhatsApp chat.

- `PO AHIDI PO-REFERENCE | YYYY-MM-DD` records the supplier's promised delivery date. It is available only after the PO is submitted and accepts dates from today through one year ahead.
- `PO POKEA KAGUZI PO-REFERENCE | product | received quantity | damaged quantity | location | note` records an inspected goods receipt. The note is optional.

Example:

`PO POKEA KAGUZI PO-123 | Sukari 1kg | 50 | 3 | Main Location | Pakiti 3 zimepasuka`

In this example All 50 units are recorded as received on-hand, while 3 damaged units are marked blocked; therefore 47 units are available for sale. Damaged units never become sellable stock. The receipt, PO item totals, inventory balance, and append-only inventory movement are committed atomically and use request idempotency.

## Supplier performance

`SUPPLIER RIPOTI` now includes:
- Fill rate: received quantity compared with ordered quantity.
- On-time delivery rate: completed POs received on or before a recorded promised date.
- Open overdue POs: submitted/partially received POs whose promised date has passed.
- Damaged rate: damaged quantity divided by quantity recorded in inspected receipts.
- Average completion time from PO submission to full receipt.

## Data quality and limitations

Legacy receipts created before this feature receive a default damaged quantity of zero. That is not proof they were physically inspected; the report labels the basis as recorded inspected receipts and the documentation calls out the limitation.

On-time scoring includes only completed POs with a recorded promised date. It does not infer a promise date where none was entered. Quality scoring includes only receipts recorded through the inspection command.

The RPCs are SECURITY DEFINER with an empty search path and service_role-only execution. They do not contact suppliers, send supplier messages, make payments, or automatically reject returns. Damaged quantities are blocked from sale pending a separate manager decision or disposition workflow.

## Live status

Database functions and webhook command paths are deployed. No real WhatsApp merchant message has been tested because the project still has no active WABA connection.
