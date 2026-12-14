# KhanWHSP supplier claims and returns

## WhatsApp commands

Only shop owners and managers can create, update, or close supplier claims.

- `CLAIM FUNGUA PO-REFERENCE | product | quantity | reason` opens a claim against damaged units recorded by an inspected purchase receipt.
- `CLAIMS` lists the latest claims and their statuses.
- `CLAIM JIBU SC-XXXXXXXX | KUBALI/KATAA | replacement/refund/credit_note/no_recovery | note` records the supplier's response. Accepted claims must choose replacement, refund, or credit note. Rejected claims must use `no_recovery`.
- `CLAIM RUDISHA SC-XXXXXXXX | quantity | note` records physically returning accepted damaged goods to the supplier and removes those units from both on-hand and blocked stock.
- `CLAIM BADILISHA SC-XXXXXXXX | location | received quantity | damaged quantity | note` receives replacement goods. Good replacements increase sellable stock; damaged replacements increase blocked stock. The claim is automatically settled only when the full claimed quantity has been received in good condition.
- `CLAIM FUNGA SC-XXXXXXXX | evidence note` closes supplier-accepted refund or credit-note claims only after the manager confirms the remedy was actually completed.

Example:

`CLAIM FUNGUA PO-123 | Sukari 1kg | 3 | Pakiti zimepasuka wakati wa kupokea`

## Controls

- Claims are linked to a specific shop, supplier, purchase order, PO item, and inspected receipt. Returns and replacement deliveries are also linked to the claim.
- A claim cannot exceed the damaged quantity remaining on that specific receipt after earlier claims.
- Each create/respond/settle operation is idempotent using a request UUID.
- Status transitions are controlled: open -> supplier_accepted or supplier_rejected; supplier_accepted -> settled.
- Claim events are append-only audit events and retain actor, status transition, remedy, note, and timestamp.
- Only service_role can execute the RPCs; tables are private and RLS-enabled.
- The snapshot is read-only and does not expose customer data.

## Important business boundary

This feature records a claim and evidence of the supplier's response. It does not send messages to the supplier, transfer money, issue refunds, or create supplier credit in accounting. It does record physical goods returns and replacement receipts with inventory movements. It does not automatically issue refunds or pay the supplier. Replacement goods must still go through the normal inspected purchase-receipt process. A manager must only close a claim after verifying the real-world remedy.

## Live status

Database workflow and WhatsApp webhook commands are deployed. Live WhatsApp testing remains blocked until a WABA is connected and verified.
