CREATE SCHEMA IF NOT EXISTS private;

CREATE TABLE IF NOT EXISTS private.whatsapp_customer_language_preferences (
  phone_number_id text NOT NULL CHECK (phone_number_id ~ '^[0-9]{5,30}$'),
  sender_hash text NOT NULL CHECK (sender_hash ~ '^[0-9a-f]{64}$'),
  language text NOT NULL DEFAULT 'sw' CHECK (language IN ('sw','en')),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (phone_number_id, sender_hash)
);

CREATE TABLE IF NOT EXISTS private.whatsapp_manager_language_preferences (
  phone_number_id text NOT NULL CHECK (phone_number_id ~ '^[0-9]{5,30}$'),
  sender_hash text NOT NULL CHECK (sender_hash ~ '^[0-9a-f]{64}$'),
  language text NOT NULL DEFAULT 'sw' CHECK (language IN ('sw','en')),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (phone_number_id, sender_hash)
);

ALTER TABLE private.whatsapp_customer_language_preferences ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_manager_language_preferences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.whatsapp_customer_language_preferences FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE private.whatsapp_manager_language_preferences FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE private.whatsapp_customer_language_preferences TO service_role;
GRANT SELECT, INSERT, UPDATE ON TABLE private.whatsapp_manager_language_preferences TO service_role;

CREATE OR REPLACE FUNCTION private.whatsapp_set_customer_language(
  p_phone_number_id text, p_sender_hash text, p_language text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF p_phone_number_id IS NULL OR p_phone_number_id !~ '^[0-9]{5,30}$'
     OR p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
     OR p_language NOT IN ('sw','en') THEN
    RAISE EXCEPTION 'Invalid WhatsApp language preference input';
  END IF;
  INSERT INTO private.whatsapp_customer_language_preferences
    (phone_number_id, sender_hash, language, updated_at)
  VALUES (p_phone_number_id, p_sender_hash, p_language, now())
  ON CONFLICT (phone_number_id, sender_hash)
  DO UPDATE SET language = excluded.language, updated_at = now();
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION private.whatsapp_get_customer_language(
  p_phone_number_id text, p_sender_hash text
)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT coalesce(
    (SELECT pref.language
     FROM private.whatsapp_customer_language_preferences pref
     WHERE pref.phone_number_id = p_phone_number_id
       AND pref.sender_hash = p_sender_hash),
    'sw'
  );
$function$;

CREATE OR REPLACE FUNCTION private.whatsapp_set_manager_language(
  p_phone_number_id text, p_sender_hash text, p_language text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF p_phone_number_id IS NULL OR p_phone_number_id !~ '^[0-9]{5,30}$'
     OR p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
     OR p_language NOT IN ('sw','en') THEN
    RAISE EXCEPTION 'invalid_manager_language_input';
  END IF;
  INSERT INTO private.whatsapp_manager_language_preferences
    (phone_number_id, sender_hash, language, updated_at)
  VALUES (p_phone_number_id, p_sender_hash, p_language, now())
  ON CONFLICT (phone_number_id, sender_hash)
  DO UPDATE SET language = excluded.language, updated_at = now();
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION private.whatsapp_get_manager_language(
  p_phone_number_id text, p_sender_hash text
)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT coalesce(
    (SELECT language
     FROM private.whatsapp_manager_language_preferences
     WHERE phone_number_id = p_phone_number_id
       AND sender_hash = p_sender_hash),
    'sw'
  );
$function$;

REVOKE ALL ON FUNCTION private.whatsapp_set_customer_language(text,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.whatsapp_get_customer_language(text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.whatsapp_set_manager_language(text,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.whatsapp_get_manager_language(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.whatsapp_set_customer_language(text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION private.whatsapp_get_customer_language(text,text) TO service_role;
GRANT EXECUTE ON FUNCTION private.whatsapp_set_manager_language(text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION private.whatsapp_get_manager_language(text,text) TO service_role;
