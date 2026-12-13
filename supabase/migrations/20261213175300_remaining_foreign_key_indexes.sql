-- Cover the remaining foreign-key lookup paths identified by the Supabase performance advisor.
create index if not exists inventory_balances_product_fk_idx
 on private.inventory_balances(product_id);
create index if not exists inventory_balances_shop_location_fk_idx
 on private.inventory_balances(shop_id,location_id);
create index if not exists inventory_movements_actor_user_fk_idx
 on private.inventory_movements(actor_user_id);
create index if not exists inventory_movements_product_fk_idx
 on private.inventory_movements(product_id);
create index if not exists inventory_movements_shop_location_fk_idx
 on private.inventory_movements(shop_id,location_id);
create index if not exists inventory_product_settings_product_fk_idx
 on private.inventory_product_settings(product_id);
create index if not exists order_payment_events_intent_fk_idx
 on private.order_payment_events(payment_intent_id);
create index if not exists whatsapp_command_audit_actor_fk_idx
 on private.whatsapp_command_audit(actor_user_id);
create index if not exists whatsapp_command_sessions_shop_fk_idx
 on private.whatsapp_command_sessions(shop_id);
create index if not exists whatsapp_connection_audit_actor_fk_idx
 on private.whatsapp_connection_audit(actor_user_id);
create index if not exists whatsapp_link_codes_shop_fk_idx
 on private.whatsapp_link_codes(shop_id);
create index if not exists whatsapp_merchant_operators_user_fk_idx
 on private.whatsapp_merchant_operators(user_id);
create index if not exists whatsapp_operator_invites_created_by_fk_idx
 on private.whatsapp_operator_invites(created_by_user_id);
