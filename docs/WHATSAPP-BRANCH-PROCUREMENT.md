# WhatsApp Branch Procurement

Branch requests use the existing shop inventory locations. A branch is a store/warehouse location inside one shop; it is not a separate merchant tenant.

## Staff location access

Owners and managers can see all branches. Staff can only create and inspect requests for locations assigned to them.

- `BRANCH RUHUSA 2557XXXXXXXX | Jina la tawi` — owner/manager assigns an active staff WhatsApp number to a branch.
- `BRANCH ONDOA 2557XXXXXXXX | Jina la tawi` — remove that staff assignment.
- The phone number must be the WhatsApp number in international digits (for example, 2557...). The webhook HMACs it before storing; raw numbers are not written to the access table.

## Branch requisitions

- `OMBI ANZA Jina la tawi | sababu` — start a branch request.
- `OMBI BIDHAA BR-REFERENCE | jina la bidhaa | kiasi | gharama ya kipande` — add a product line.
- `OMBI TUMA BR-REFERENCE` — submit to central procurement.
- `OMBI ORODHA` — show open requests, aggregated demand by product/currency/location, available stock and net gaps, plus staff assignments for managers.
- `OMBI IDHINISHA BR-REFERENCE | maelezo` — owner/manager approval.
- `OMBI KATAA BR-REFERENCE | sababu` — reject with an audit reason.
- `OMBI GEUZA BR-REFERENCE | supplier` — convert an approved branch request into a multi-line purchase order.

## Controls

- Request lines are editable only while the request is draft. Product must belong to the same shop and be available.
- Staff access is location-scoped; manager/owner access spans the shop.
- Requesters cannot approve, reject or convert their own requests. A manager-originated request requires owner decision.
- Conversion is one-time and retry-safe: repeated conversion requests return the existing PO rather than creating another one; a unique source-request link also prevents duplicates. It creates a PO draft and starts the existing separate PO approval workflow; it does not message a supplier or spend money.
- The generated PO is tied to its destination branch. The database rejects goods receipts into a different location. Inventory is updated only by the existing verified goods-receipt RPC.
- Audit events are append-only. Branch tables are private, RLS-enabled and callable only through service-role RPCs.
- Aggregated demand is a planning view, not an automatic consolidated supplier order. Multiple branches currently produce their own destination-specific POs so receipts remain correctly allocated. Supplier-level pooled purchasing is a later phase.


## Cross-branch stock balancing recommendations

Owners and managers can send `OMBI UGAVI` to inspect a read-only recommendation for moving existing stock from locations with a surplus to locations with an approved, submitted demand. The calculation uses available stock (on-hand less reserved and blocked units), groups by product across active locations, and allocates source surplus to destination shortages without recommending more units than either side can supply or receive.

The response also reports the remaining purchase gap after possible internal transfers. This is a planning recommendation only: it does not create a stock transfer, reserve inventory, change balances, or create a supplier purchase order. Staff cannot access the cross-branch view. Any actual movement must use the existing inventory transfer lifecycle and its dispatch/receipt controls.


## Inter-branch stock transfer lifecycle

The stock balancing recommendation is read-only. An owner or manager can create a controlled transfer request with:

`UGAVI ANZA source location | destination location | product | quantity | note`

The request returns a `TR-...` reference. After checking it, an owner or manager dispatches it with `UGAVI TUMA TR-...`. Dispatch re-locks and rechecks source available stock, deducts source on-hand units, and writes an append-only `transfer_out` inventory movement. The destination confirms receipt with `UGAVI POKEA TR-... | note`; staff can receive only when assigned to that destination location. Receipt adds destination on-hand units and an append-only `transfer_in` movement.

Transfer state is requested → dispatched → received. Request creation is idempotent by request ID; dispatch and receipt are state-guarded and duplicate-safe. The event log is append-only. This workflow moves stock only after dispatch/receipt actions; a recommendation never changes inventory by itself. It does not yet handle partial receipt, damage/loss, courier tracking, or automatic transport assignment.
