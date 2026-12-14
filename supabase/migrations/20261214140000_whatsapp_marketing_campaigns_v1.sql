CREATE TABLE IF NOT EXISTS private.whatsapp_marketing_consents (
 shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 sender_hash text NOT NULL CHECK (length(sender_hash) BETWEEN 32 AND 128),
 consented_at timestamptz NOT NULL DEFAULT now(),
 revoked_at timestamptz,
 source text NOT NULL DEFAULT 'whatsapp',
 PRIMARY KEY(shop_id,sender_hash)
);

CREATE TABLE IF NOT EXISTS private.whatsapp_marketing_campaigns (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 created_by_sender_hash text NOT NULL,
 campaign_name text NOT NULL CHECK (length(campaign_name) BETWEEN 2 AND 80),
 message_body text NOT NULL CHECK (length(message_body) BETWEEN 2 AND 900),
 status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','pending_approval','approved','sending','sent','cancelled','failed')),
 audience_count integer NOT NULL DEFAULT 0 CHECK (audience_count >= 0),
 template_name text,
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS whatsapp_marketing_campaigns_shop_created_idx
 ON private.whatsapp_marketing_campaigns(shop_id,created_at DESC);

ALTER TABLE private.whatsapp_marketing_consents ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_marketing_campaigns ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.whatsapp_marketing_consents,private.whatsapp_marketing_campaigns FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE,DELETE ON private.whatsapp_marketing_consents TO service_role;
GRANT SELECT,INSERT,UPDATE ON private.whatsapp_marketing_campaigns TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_set_marketing_consent(p_shop_id uuid,p_sender_hash text,p_enabled boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
BEGIN
 IF auth.role() IS NOT NULL AND auth.role()<>'service_role' THEN RAISE EXCEPTION 'Service role required'; END IF;
 IF p_shop_id IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'Invalid marketing consent identity'; END IF;
 IF p_enabled THEN
  INSERT INTO private.whatsapp_marketing_consents(shop_id,sender_hash,consented_at,revoked_at,source)
  VALUES(p_shop_id,p_sender_hash,now(),NULL,'whatsapp')
  ON CONFLICT(shop_id,sender_hash) DO UPDATE SET consented_at=now(),revoked_at=NULL,source='whatsapp';
 ELSE
  UPDATE private.whatsapp_marketing_consents SET revoked_at=now()
  WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND revoked_at IS NULL;
 END IF;
 RETURN jsonb_build_object('enabled',p_enabled);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_create_marketing_campaign(p_shop_id uuid,p_sender_hash text,p_name text,p_body text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_id uuid; v_count integer;
BEGIN
 IF auth.role() IS NOT NULL AND auth.role()<>'service_role' THEN RAISE EXCEPTION 'Service role required'; END IF;
 IF p_shop_id IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
   OR length(trim(p_name)) NOT BETWEEN 2 AND 80 OR length(trim(p_body)) NOT BETWEEN 2 AND 900 THEN
  RAISE EXCEPTION 'Invalid campaign details';
 END IF;
 SELECT count(*)::integer INTO v_count FROM private.whatsapp_marketing_consents
 WHERE shop_id=p_shop_id AND revoked_at IS NULL;
 INSERT INTO private.whatsapp_marketing_campaigns(shop_id,created_by_sender_hash,campaign_name,message_body,audience_count)
 VALUES(p_shop_id,p_sender_hash,trim(p_name),trim(p_body),v_count)
 RETURNING id INTO v_id;
 RETURN jsonb_build_object('id',v_id,'reference',upper(left(replace(v_id::text,'-',''),8)),'audience_count',v_count,'status','draft');
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_list_marketing_campaigns(p_shop_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_rows jsonb;
BEGIN
 IF auth.role() IS NOT NULL AND auth.role()<>'service_role' THEN RAISE EXCEPTION 'Service role required'; END IF;
 IF p_shop_id IS NULL THEN RAISE EXCEPTION 'Shop required'; END IF;
 SELECT COALESCE(jsonb_agg(jsonb_build_object(
  'reference',upper(left(replace(id::text,'-',''),8)),'name',campaign_name,'status',status,
  'audience_count',audience_count,'created_at',created_at
 ) ORDER BY created_at DESC),'[]'::jsonb)
 INTO v_rows FROM (
  SELECT * FROM private.whatsapp_marketing_campaigns WHERE shop_id=p_shop_id ORDER BY created_at DESC LIMIT 20
 ) c;
 RETURN v_rows;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_set_marketing_consent(uuid,text,boolean) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_create_marketing_campaign(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_list_marketing_campaigns(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_set_marketing_consent(uuid,text,boolean) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_marketing_campaign(uuid,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_list_marketing_campaigns(uuid) TO service_role;
