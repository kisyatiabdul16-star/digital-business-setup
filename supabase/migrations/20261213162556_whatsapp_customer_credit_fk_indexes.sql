-- Cover the composite account/shop and actor foreign keys for credit-ledger maintenance.
create index whatsapp_customer_credit_entries_account_shop_fk_idx
 on private.whatsapp_customer_credit_entries(account_id,shop_id);
create index whatsapp_customer_credit_entries_recorded_by_fk_idx
 on private.whatsapp_customer_credit_entries(recorded_by_user_id);