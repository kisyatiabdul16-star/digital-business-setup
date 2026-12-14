# KhanWHSP supplier claims and returns

## WhatsApp commands

Only shop owners and managers can create, update, or close supplier claims.

- `CLAIM FUNGUA PO-REFERENCE | product | quantity | reason` opens a claim against damaged units recorded by an inspected purchase receipt.
- `CLAIMS` lists the latest claims and their statuses.
- `CLAIM JIBU SC-XXXXXXXX | KUBALI/KATAA | replacement/refund/credit_note/no_recovery | note` records the supplier's response. Accepted claims must choose replacement, refund, or credit note. Rejected claims must use `no_recovery`.
- `CLAIM FUNGA SC-XXXXXXXX | evidence note` closes a supplier-accepted claim only after the manager confirms the promised remedy was actually completed.

Example:

`CLAIM FUNGUA PO-123 | Sukari 1kg | 3 | Pakiti zimepasuka wakati wa kupokea`

## Controls

- Claims are linked to a specific shop, supplier, purchase order, PO item, and inspected receipt.
- A claim cannot exceed the damaged quantity remaining on that specific receipt after earlier claims.
- Each create/respond/settle operation is idempotent using a request UUID.
- Status transitions are controlled: open -> supplier_accepted or supplier_rejected; supplier_accepted -> settled.
- Claim events are append-only audit events and retain actor, status transition, remedy, note, and timestamp.
- Only service_role can execute the RPCs; tables are private and RLS-enabled.
- The snapshot is read-only and does not expose customer data.

## Important business boundary

This feature records a claim and evidence of the supplier's response. It does not send messages to the supplier, transfer money, issue refunds, create supplier credit in accounting, receive replacement goods, or change inventory. The claims workflow does not issue refunds or change inventory. Replacement goods must still go through the normal inspected purchase-receipt process. A manager must only close a claim after verifying the real-world remedy.

## Live status

Database workflow and WhatsApp webhook commands are deployed. Live WhatsApp testing remains blocked until a WABA is connected and verified.
