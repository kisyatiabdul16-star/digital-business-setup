import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(
  new URL("../supabase/migrations/20261219190000_harden_whatsapp_cancel_action.sql", import.meta.url),
  "utf8",
);

assert.match(migration, /SECURITY DEFINER/);
assert.match(migration, /SET search_path TO ''/);
assert.match(migration, /s\.sender_hash = p_sender_hash/);
assert.match(migration, /s\.confirmation_hash = p_confirmation_hash/);
assert.match(migration, /s\.status = 'pending'/);
assert.match(migration, /s\.expires_at > pg_catalog\.now\(\)/);
assert.match(migration, /o\.sender_hash = s\.sender_hash/);
assert.match(migration, /o\.status = 'active'/);
assert.match(migration, /sh\.status = 'active'/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_manager_cancel_action\(text,text\)/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_manager_cancel_action\(text,text\)\s+TO service_role, postgres/);

assert.match(migration, /o\\.shop_id = s\\.shop_id/, "Operator must belong to the same shop as the pending session.");
assert.match(migration, /sh\\.id = o\\.shop_id/, "Operator must resolve to the same shop.");
assert.match(migration, /RETURN FOUND;/, "Return true only when this exact pending session was cancelled.");
assert.match(migration, /FROM PUBLIC, anon, authenticated/);
assert.doesNotMatch(migration, /whatsapp_manager_(?:confirm|execute|apply)_/, "Cancellation must not execute the underlying business action.");
assert.equal((migration.match(/UPDATE private\\.whatsapp_command_sessions/gi) || []).length, 1, "Only the matching command session may be updated.");
console.log("WhatsApp cancel action requires the same sender's active operator and an unexpired pending session.");
