import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const ALLOWED_ORIGIN = "https://kisyatiabdul16-star.github.io";
const corsHeaders = {
  "Access-Control-Allow-Origin": ALLOWED_ORIGIN,
  "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Max-Age": "86400",
  "Vary": "Origin",
};

function respond(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json; charset=utf-8" },
  });
}

async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function randomCode(): string {
  const bytes = new Uint32Array(1);
  crypto.getRandomValues(bytes);
  return String(1_000_000_000 + bytes[0]);
}

const supabaseUrl = Deno.env.get("SUPABASE_URL");
const secretKeysRaw = Deno.env.get("SUPABASE_SECRET_KEYS");
const legacyServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
let serviceKey = legacyServiceKey;
if (secretKeysRaw) {
  try {
    const keys = JSON.parse(secretKeysRaw);
    serviceKey = keys.default || serviceKey;
  } catch {
    // Use only the platform-injected legacy fallback.
  }
}
if (!supabaseUrl || !serviceKey) throw new Error("Supabase server credentials are not configured.");

const admin = createClient(supabaseUrl, serviceKey, {
  auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
});

function assistantConfiguration() {
  return {
    assistantNumber: Deno.env.get("WHATSAPP_ASSISTANT_DISPLAY_NUMBER") || null,
    assistantReady: Boolean(
      Deno.env.get("WHATSAPP_PHONE_NUMBER_ID") &&
      Deno.env.get("WHATSAPP_ACCESS_TOKEN") &&
      Deno.env.get("WHATSAPP_VERIFY_TOKEN") &&
      (Deno.env.get("META_APP_SECRET") || Deno.env.get("WHATSAPP_APP_SECRET")) &&
      Deno.env.get("WHATSAPP_SENDER_HASH_SECRET") &&
      (Deno.env.get("META_GRAPH_API_VERSION") || Deno.env.get("WHATSAPP_GRAPH_API_VERSION"))
    ),
  };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    if (req.headers.get("origin") !== ALLOWED_ORIGIN) return new Response("Forbidden", { status: 403 });
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") return respond({ error: "Method not allowed." }, 405);
  if (req.headers.get("origin") !== ALLOWED_ORIGIN) return respond({ error: "Origin is not allowed." }, 403);

  const bearer = (req.headers.get("authorization") || "").match(/^Bearer\s+(.+)$/i)?.[1];
  if (!bearer || bearer.length < 20) return respond({ error: "Authentication required." }, 401);

  let body: Record<string, unknown>;
  try {
    const raw = await req.text();
    if (new TextEncoder().encode(raw).byteLength > 4096) return respond({ error: "Request too large." }, 413);
    body = JSON.parse(raw);
    if (!body || typeof body !== "object" || Array.isArray(body)) throw new Error("Invalid body");
  } catch {
    return respond({ error: "Invalid request." }, 400);
  }

  const { data: userData, error: userError } = await admin.auth.getUser(bearer);
  if (userError || !userData.user) return respond({ error: "Your session has expired. Sign in again." }, 401);
  const ownerId = userData.user.id;
  const action = body.action;

  if (action === "status") {
    const { data, error } = await admin.rpc("whatsapp_owner_link_status", { p_owner_id: ownerId });
    if (error) {
      console.error("WhatsApp link status failed:", error.message);
      return respond({ error: "Could not load WhatsApp connection status." }, 503);
    }
    return respond({ status: data, ...assistantConfiguration() });
  }

  if (action === "revoke") {
    const { data, error } = await admin.rpc("whatsapp_revoke_owner_link", { p_owner_id: ownerId });
    if (error || data !== true) {
      console.error("WhatsApp link revocation failed:", error?.message || "not revoked");
      return respond({ error: "Could not disconnect the WhatsApp number." }, 503);
    }
    return respond({ revoked: true });
  }

  if (action !== "issue_code") return respond({ error: "Unsupported action." }, 400);

  const code = randomCode();
  const codeHash = await sha256Hex(code);
  const { data, error } = await admin.rpc("whatsapp_issue_link_code", {
    p_owner_id: ownerId,
    p_code_hash: codeHash,
  });
  if (error || !data?.shop_id) {
    console.warn("WhatsApp link-code issue rejected:", error?.code || "unknown");
    return respond({ error: error?.message || "An active shop is required before linking WhatsApp." }, 400);
  }
  return respond({ code, shopName: data.shop_name, expiresAt: data.expires_at, ...assistantConfiguration() });
});
