import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const APP_ORIGIN = "https://kisyatiabdul16-star.github.io";
const CORS = {
  "Access-Control-Allow-Origin": APP_ORIGIN,
  "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Max-Age": "86400",
  "Vary": "Origin",
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff",
};

function reply(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" },
  });
}

function readSecretKey(): string {
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (legacy) return legacy;
  const raw = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (raw) {
    try {
      const keys = JSON.parse(raw);
      if (typeof keys?.default === "string") return keys.default;
    } catch {
      // Never log secret material.
    }
  }
  return "";
}

const url = Deno.env.get("SUPABASE_URL") || "";
const serviceKey = readSecretKey();
const admin = url && serviceKey
  ? createClient(url, serviceKey, {
      auth: {
        persistSession: false,
        autoRefreshToken: false,
        detectSessionInUrl: false,
      },
    })
  : null;

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.headers.get("origin") !== APP_ORIGIN) {
    return reply({ error: "origin_not_allowed" }, 403);
  }
  if (req.method !== "POST") return reply({ error: "method_not_allowed" }, 405);
  if (!admin) return reply({ error: "server_not_configured" }, 503);

  let stage = "read_authorization";
  try {
    const bearer = (req.headers.get("authorization") || "")
      .match(/^Bearer\s+(.+)$/i)?.[1] || "";
    if (bearer.length < 20) return reply({ error: "auth_required" }, 401);

    stage = "verify_user";
    const { data: authData, error: authError } = await admin.auth.getUser(bearer);
    if (authError || !authData.user) {
      return reply({ error: "auth_required" }, 401);
    }

    stage = "resolve_owner_shop";
    const { data: ownerStatus, error: ownerStatusError } = await admin.rpc(
      "whatsapp_owner_link_status",
      { p_owner_id: authData.user.id },
    );

    if (ownerStatusError) {
      console.error("notification_status_owner_lookup_failed", {
        code: ownerStatusError.code,
        message: ownerStatusError.message,
      });
      return reply({ error: "shop_lookup_failed" }, 500);
    }

    const shopId = ownerStatus?.shop_id;
    if (!ownerStatus?.has_shop || !shopId) {
      return reply({ error: "shop_not_found" }, 404);
    }

    stage = "load_delivery_snapshot";
    const { data, error } = await admin.rpc(
      "whatsapp_notification_delivery_snapshot",
      { p_shop_id: shopId },
    );

    if (error) {
      console.error("notification_status_snapshot_failed", {
        code: error.code,
        message: error.message,
      });
      return reply({ error: "snapshot_unavailable" }, 500);
    }

    return reply({ success: true, snapshot: data });
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    console.error("notification_status_unhandled_error", { stage, message });
    return reply({ error: "unexpected_error", stage }, 500);
  }
});
