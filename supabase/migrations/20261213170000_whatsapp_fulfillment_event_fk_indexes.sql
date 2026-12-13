-- Cover foreign keys on the fulfillment event ledger for delete/update checks and joins.
create index if not exists whatsapp_fulfillment_events_fulfillment_fk_idx
  on private.whatsapp_fulfillment_events(fulfillment_id);
create index if not exists whatsapp_fulfillment_events_order_fk_idx
  on private.whatsapp_fulfillment_events(order_id);
create index if not exists whatsapp_fulfillment_events_actor_fk_idx
  on private.whatsapp_fulfillment_events(actor_user_id)
  where actor_user_id is not null;
