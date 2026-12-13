-- Allow the already implemented, confirmation-protected fulfillment action type.
alter table private.whatsapp_command_sessions
  drop constraint if exists whatsapp_command_sessions_action_type_check;

alter table private.whatsapp_command_sessions
  add constraint whatsapp_command_sessions_action_type_check
  check (action_type = any (array[
    'add_product'::text,
    'update_price'::text,
    'update_order_status'::text,
    'update_fulfillment'::text
  ]));

-- Ensure the fulfillment event trigger function is not directly callable by API roles.
revoke all on function private.reject_fulfillment_event_mutation() from public, anon, authenticated, service_role;
