# KhanWHSP supplier settlement and procurement finance

## WhatsApp commands

Only shop owners and managers can register supplier invoices, record payments, and apply supplier credit notes.

- `PO ANKARA PO-REFERENCE | supplier-invoice-number | amount | YYYY-MM-DD | YYYY-MM-DD/-` registers an invoice against a submitted, partially received, or received purchase order. Use `-` when there is no due date.
- `PO LIPA SI-XXXXXXXX | amount | cash/bank_transfer/mobile_money/cheque/other | payment-reference/- | note` records an installment against an invoice. Non-cash methods require a reference.
- `PO CREDIT SI-XXXXXXXX | SC-XXXXXXXX | credit-note-number | amount | note` records a supplier-issued credit note against an invoice and an accepted credit-note claim from the same supplier and same purchase order.
- `SUPPLIER FEDHA` shows invoice balances, payments, credit notes, overdue balances and per-currency totals.

## Controls

- Invoices are linked to a shop, supplier and submitted purchase order. Supplier invoice numbers are unique per supplier/shop.
- Multiple installments are supported. The invoice row is locked while a payment or credit note is recorded, preventing concurrent overpayment.
- Payment totals and credit notes cannot exceed the invoice outstanding amount.
- Credit notes are capped at the claimed damaged-goods value, and must reference the same supplier and purchase order as the invoice.
- Recording a valid credit note settles its linked supplier claim and appends an audit event.
- Invoices, payment records and credit-note records are append-only through service-role-only insert grants; there are no public table grants.
- Finance snapshots group totals by currency. TZS and USD (or any other currencies) are never added together.
- RPCs use SECURITY DEFINER with an empty search_path and are executable only by service_role. WhatsApp webhook checks owner/manager role before calling them.

## Financial truth and boundaries

- `PO ANKARA` records the supplier invoice received by the business.
- `PO LIPA` records a payment that the owner/manager says was made. It does not initiate a bank/mobile-money transfer and does not independently verify a provider transaction.
- `PO CREDIT` records a supplier-issued credit note against a specific accepted claim. It is not a cash refund.
- The workflow does not debit a bank account, issue a refund, initiate mobile-money payments, or mark any customer payment as paid.
- A payment record is an accounting record, not independent proof of settlement. Keep the actual receipt/reference with the business records.

## QA

The database transaction tests cover invoice registration, partial installment, overpayment rejection, per-currency reporting, damaged-goods claim linkage, accepted credit note, invoice balance reduction and claim settlement. Test transactions roll back and leave no QA records.

## Live status

The database RPCs and WhatsApp webhook commands are deployed. Real WhatsApp command testing still requires a connected WABA. Actual bank/mobile-money payment verification is not part of this feature.
