drop function if exists public.whatsapp_manager_create_operator_invite(text,text,text,text);
create index if not exists whatsapp_merchant_operators_shop_status_linked_idx
 on private.whatsapp_merchant_operators(shop_id,status,linked_at desc);
create index if not exists whatsapp_operator_invites_expiry_idx
 on private.whatsapp_operator_invites(expires_at)
 where accepted_at is null and revoked_at is null;
