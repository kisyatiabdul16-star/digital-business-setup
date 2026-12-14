# KhanWHSP procurement planning and approval engine

## WhatsApp commands

- `PO ANZA supplier | product | quantity | unit cost` creates a draft. A draft is not yet sent to the supplier.
- `PO IDHINI PO-REFERENCE | business reason` requests approval for a draft.
- `MANUNUZI IDHINI` lists pending approval requests.
- `PO KUBALI PO-REFERENCE | approval note` approves a request within the approver's authority.
- `PO KATAA PO-REFERENCE | rejection reason` rejects a pending request; owner only.
- `MANUNUZI SERA` shows manager approval limits, monthly budgets and this month's approved commitments.
- `MANUNUZI BAJETI | TZS | amount` sets a monthly purchase budget; use `-` to remove the limit. Owner only.
- `MANUNUZI KIWANGO | TZS | amount` sets the manager approval limit for that currency; owner only.
- `PO TUMA PO-REFERENCE` can submit only an approved draft.

## Approval model

- Default manager approval limit is zero for each currency. Until an owner sets a limit, only an owner can approve a purchase.
- Owners can approve purchases at any amount, but an optional monthly budget applies to all approvers.
- If a purchase would exceed the monthly budget, only an owner can approve it with an explicit `OVERRIDE BAJETI` note; the override is recorded in the audit event.
- Monthly spend is counted by approval timestamp and currency, so commitments approved this month are counted even if the PO was drafted earlier.
- Managers can approve only manager-requested purchases within the configured limit.
- A manager cannot approve their own request. A second active manager must approve it.
- An owner-requested purchase must be approved by an owner.
- Only owners can reject a pending request or change approval policy.
- Approval is a separate state from PO fulfilment: approval does not send a supplier message, receive stock, create an invoice, or move money.
- PO submission is blocked in the database unless approval_status is approved, including direct RPC attempts.
- Existing already-submitted/received purchase orders are grandfathered as approved; existing draft orders require a fresh approval request.

## Audit and security

- Approval events record request, approval and rejection, amount, currency, actor role, sender hash, note and timestamp.
- Approval policies and event tables have RLS enabled and no direct grants to anon, authenticated or service_role.
- Approval RPCs are SECURITY DEFINER with empty search_path and executable only by service_role. Each mutation validates the active WhatsApp operator identity and role against the shop's operator table.
- Manager thresholds and monthly budgets are stored separately by currency; values from different currencies are never combined.
- A rejected PO cannot be submitted. It must receive a new approval request and a fresh approval decision.

## QA

Transactional rollback tests cover manager approval under limit, self-approval rejection, manager limit enforcement, owner escalation, owner rejection and the database submission gate. No QA records are retained.

## Live status

The database approval gate and WhatsApp commands are deployed. Live WhatsApp interaction still requires a connected WABA. Supplier messaging is not automatically sent by this approval workflow.
