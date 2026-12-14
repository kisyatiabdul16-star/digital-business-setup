-- Durable customer order-notification outbox.
-- Events are queued for future policy-compliant delivery; this migration does not send WhatsApp messages.
CREATE TABLE IF NOT EXISTS private.whatsapp_customer_notification_outbox (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  source_table text NOT NULL CHECK (source_table IN ('orders','whatsapp_fulfillment_events')),
  source_event_id uuid NOT NULL,
  event_type text NOT NULL CHECK (event_type IN ('order_status_changed','delivery_status_changed')),
  old_status text,
  new_status text NOT NULL,
  order_reference text NOT NULL,
  delivery_policy_state text NOT NULL DEFAULT 'awaiting_meta_template_or_service_window'
    CHECK (delivery_policy_state IN ('awaiting_meta_template_or_service_window','ready_for_policy_check','sent','failed','suppressed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  policy_checked_at timestamptz,
  sent_at timestamptz,
  last_error_code text,
  UNIQUE (source_table, source_event_id)
);

ALTER TABLE private.whatsapp_customer_notification_outbox ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.whatsapp_customer_notification_outbox FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE private.whatsapp_customer_notification_outbox TO service_role;

CREATE INDEX IF NOT EXISTS whatsapp_customer_notification_outbox_pending_idx
 ON private.whatsapp_customer_notification_outbox (delivery_policy_state, created_at)
 WHERE delivery_policy_state IN ('awaiting_meta_template_or_service_window','ready_for_policy_check');

CREATE OR REPLACE FUNCTION private.enqueue_whatsapp_order_status_notification()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
 IF NEW.status IS DISTINCT FROM OLD.status THEN
  INSERT INTO private.whatsapp_customer_notification_outbox (
   shop_id,order_id,source_table,source_event_id,event_type,old_status,new_status,order_reference
  ) VALUES (
   NEW.shop_id,NEW.id,'orders',gen_random_uuid(),'order_status_changed',
   OLD.status,NEW.status,NEW.order_reference
  );
 END IF;
 RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS orders_enqueue_whatsapp_status_notification ON public.orders;
CREATE TRIGGER orders_enqueue_whatsapp_status_notification
AFTER UPDATE OF status ON public.orders
FOR EACH ROW
WHEN (OLD.status IS DISTINCT FROM NEW.status)
EXECUTE FUNCTION private.enqueue_whatsapp_order_status_notification();

CREATE OR REPLACE FUNCTION private.enqueue_whatsapp_delivery_status_notification()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_order_reference text;
BEGIN
 SELECT o.order_reference INTO v_order_reference
 FROM public.orders o WHERE o.id=NEW.order_id AND o.shop_id=NEW.shop_id;
 IF v_order_reference IS NOT NULL THEN
  INSERT INTO private.whatsapp_customer_notification_outbox (
   shop_id,order_id,source_table,source_event_id,event_type,old_status,new_status,order_reference
  ) VALUES (
   NEW.shop_id,NEW.order_id,'whatsapp_fulfillment_events',NEW.id,
   'delivery_status_changed',NEW.old_status,NEW.new_status,v_order_reference
  ) ON CONFLICT (source_table,source_event_id) DO NOTHING;
 END IF;
 RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS whatsapp_fulfillment_events_enqueue_customer_notification ON private.whatsapp_fulfillment_events;
CREATE TRIGGER whatsapp_fulfillment_events_enqueue_customer_notification
AFTER INSERT ON private.whatsapp_fulfillment_events
FOR EACH ROW
EXECUTE FUNCTION private.enqueue_whatsapp_delivery_status_notification();

COMMENT ON TABLE private.whatsapp_customer_notification_outbox IS
 'Private durable queue of customer order/delivery status events. No message is sent until WhatsApp consent, service-window/template eligibility and Meta configuration are verified.';
