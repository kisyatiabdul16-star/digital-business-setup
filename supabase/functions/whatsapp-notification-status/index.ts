import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const APP_ORIGIN = "https://kisyatiabdul16-star.github.io";
const CORS = {
  "Access-Control-Allow-Origin": APP_ORIGIN,
  "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Max-Age": "86400",
  "Vary": "Origin",
};
function reply(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status, headers: { ...CORS, "Content-Type": "application/json; charset=utf-8" },
  });
}
function readSecretKey(): string {
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (legacy) return legacy;
  const raw = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (raw) {
    try {
      const keys = JSON.parse(raw);
      if (keys.default) return keys.default;
    } catch { /* no secret value is logged */ }
  }
  return "";
}
const url = Deno.env.get("SUPABASE_URL") || "";
const serviceKey = readSecretKey();
const admin = url && serviceKey ? createClient(url, serviceKey, {
  auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
}) : null;

Deno.serve(async (req: Request) => {
  if (req.headers.get("origin") !== APP_ORIGIN) return reply({ error: "origin_not_allowed" }, 403);
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return reply({ error: "method_not_allowed" }, 405);
  if (!admin) return reply({ error: "server_not_configured" }, 503);

  try {
    const bearer = (req.headers.get("authorization") || "").match(/^Bearer\\s+(.+)$/i)?.[1] || "";
    if (bearer.length < 20) return reply({ error: "auth_required" }, 401);
    const { data: authData, error: authError } = await admin.auth.getUser(bearer);
    if (authError || !authData.user) return reply({ error: "auth_required" }, 401);

    const { data: shop, error: shopError } = await admin.from("shops")
      .select("id").eq("owner_id", authData.user.id).maybeSingle();
    if (shopError) return reply({ error: "shop_lookup_failed" }, 500);
    if (!shop?.id) return reply({ error: "shop_not_found" }, 404);

    const { data, error } = await admin.rpc("whatsapp_notification_delivery_snapshot", {
      p_shop_id: shop.id,
    });
    if (error) {
      console.error("notification_snapshot_failed", error.message);
      return reply({ error: "snapshot_unavailable" }, 500);
    }
    return reply({ success: true, snapshot: data });
  } catch {
    return reply({ error: "unexpected_error" }, 500);
  }
});
