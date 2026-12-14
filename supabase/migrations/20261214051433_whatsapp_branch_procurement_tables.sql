CREATE TABLE private.whatsapp_branch_purchase_requests (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 location_id uuid NOT NULL, request_reference text NOT NULL, currency text NOT NULL DEFAULT 'TZS' CHECK(currency ~ '^[A-Z]{3}$'),
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 3 AND 500),
 status text NOT NULL DEFAULT 'draft' CHECK(status IN ('draft','submitted','approved','rejected','converted','cancelled')),
 requested_by_sender_hash text NOT NULL CHECK(requested_by_sender_hash ~ '^[0-9a-f]{64}$'),
 requester_role text NOT NULL CHECK(requester_role IN ('owner','manager','staff')),
 approved_by_sender_hash text, rejected_by_sender_hash text, approved_at timestamptz, rejected_at timestamptz,
 converted_purchase_order_id uuid, created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(shop_id,id), UNIQUE(shop_id,request_reference),
 FOREIGN KEY(shop_id,location_id) REFERENCES private.inventory_locations(shop_id,id)
);
CREATE TABLE private.whatsapp_branch_purchase_request_items (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), shop_id uuid NOT NULL, request_id uuid NOT NULL,
 product_id uuid NOT NULL REFERENCES public.products(id), product_name_snapshot text NOT NULL CHECK(length(btrim(product_name_snapshot)) BETWEEN 1 AND 200),
 quantity_requested bigint NOT NULL CHECK(quantity_requested BETWEEN 1 AND 1000000000),
 estimated_unit_cost numeric(20,2) NOT NULL CHECK(estimated_unit_cost BETWEEN 0 AND 1000000000000),
 created_at timestamptz NOT NULL DEFAULT now(), UNIQUE(request_id,product_id),
 FOREIGN KEY(shop_id,request_id) REFERENCES private.whatsapp_branch_purchase_requests(shop_id,id) ON DELETE CASCADE
);
CREATE TABLE private.whatsapp_branch_purchase_request_events (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), shop_id uuid NOT NULL, request_id uuid NOT NULL, request_reference text NOT NULL,
 event_type text NOT NULL CHECK(event_type IN ('created','item_added','submitted','approved','rejected','converted','cancelled')),
 actor_role text NOT NULL CHECK(actor_role IN ('owner','manager','staff')),
 actor_sender_hash text NOT NULL CHECK(actor_sender_hash ~ '^[0-9a-f]{64}$'), note text, created_at timestamptz NOT NULL DEFAULT now(),
 FOREIGN KEY(shop_id,request_id) REFERENCES private.whatsapp_branch_purchase_requests(shop_id,id) ON DELETE CASCADE
);
CREATE TABLE private.whatsapp_operator_location_access (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), shop_id uuid NOT NULL, sender_hash text NOT NULL CHECK(sender_hash ~ '^[0-9a-f]{64}$'),
 location_id uuid NOT NULL, granted_by_sender_hash text NOT NULL CHECK(granted_by_sender_hash ~ '^[0-9a-f]{64}$'),
 created_at timestamptz NOT NULL DEFAULT now(), UNIQUE(shop_id,sender_hash,location_id),
 FOREIGN KEY(shop_id,sender_hash) REFERENCES private.whatsapp_merchant_operators(shop_id,sender_hash) ON DELETE CASCADE,
 FOREIGN KEY(shop_id,location_id) REFERENCES private.inventory_locations(shop_id,id) ON DELETE CASCADE
);
ALTER TABLE private.whatsapp_purchase_orders
 ADD COLUMN destination_location_id uuid,
 ADD COLUMN source_branch_request_id uuid,
 ADD CONSTRAINT whatsapp_purchase_orders_destination_location_fk FOREIGN KEY(shop_id,destination_location_id) REFERENCES private.inventory_locations(shop_id,id),
 ADD CONSTRAINT whatsapp_purchase_orders_source_branch_request_fk FOREIGN KEY(shop_id,source_branch_request_id) REFERENCES private.whatsapp_branch_purchase_requests(shop_id,id),
 ADD CONSTRAINT whatsapp_purchase_orders_source_branch_request_unique UNIQUE(shop_id,source_branch_request_id);
ALTER TABLE private.whatsapp_branch_purchase_requests ADD CONSTRAINT whatsapp_branch_purchase_requests_converted_po_fk
 FOREIGN KEY(shop_id,converted_purchase_order_id) REFERENCES private.whatsapp_purchase_orders(shop_id,id);
CREATE INDEX whatsapp_branch_purchase_requests_location_status_idx ON private.whatsapp_branch_purchase_requests(shop_id,location_id,status,created_at DESC);
CREATE INDEX whatsapp_branch_purchase_request_items_product_fk_idx ON private.whatsapp_branch_purchase_request_items(product_id);
CREATE INDEX whatsapp_branch_purchase_request_items_request_fk_idx ON private.whatsapp_branch_purchase_request_items(shop_id,request_id);
CREATE INDEX whatsapp_branch_purchase_request_events_request_fk_idx ON private.whatsapp_branch_purchase_request_events(shop_id,request_id,created_at DESC);
CREATE INDEX whatsapp_operator_location_access_location_fk_idx ON private.whatsapp_operator_location_access(shop_id,location_id);
ALTER TABLE private.whatsapp_branch_purchase_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_branch_purchase_request_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_branch_purchase_request_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_operator_location_access ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.whatsapp_branch_purchase_requests,private.whatsapp_branch_purchase_request_items,private.whatsapp_branch_purchase_request_events,private.whatsapp_operator_location_access FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON private.whatsapp_branch_purchase_requests,private.whatsapp_branch_purchase_request_items TO service_role;
GRANT SELECT,INSERT ON private.whatsapp_branch_purchase_request_events TO service_role;
GRANT SELECT,INSERT,DELETE ON private.whatsapp_operator_location_access TO service_role;