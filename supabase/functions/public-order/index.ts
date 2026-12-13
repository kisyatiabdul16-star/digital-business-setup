import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const ALLOWED_ORIGIN = "https://kisyatiabdul16-star.github.io";
const SHORT_LIMIT = 10;
const DAILY_LIMIT = 60;
const MAX_BODY_BYTES = 32 * 1024;

const corsHeaders = {
  "Access-Control-Allow-Origin": ALLOWED_ORIGIN,
  "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Max-Age": "86400",
  "Vary": "Origin",
};

function jsonResponse(body: unknown, status = 200, extraHeaders: Record<string, string> = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, ...extraHeaders, "Content-Type": "application/json; charset=utf-8" },
  });
}

function isUuid(value: unknown): value is string {
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}

async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function getClientIp(req: Request): string | null {
  const candidates = [
    req.headers.get("cf-connecting-ip"),
    req.headers.get("x-real-ip"),
    req.headers.get("x-forwarded-for")?.split(",")[0]?.trim(),
  ];
  for (const candidate of candidates) {
    if (candidate && candidate.length <= 64 && !/[\s,]/.test(candidate)) return candidate;
  }
  return null;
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
    // Keep the legacy injected key as a compatibility fallback.
  }
}

if (!supabaseUrl || !serviceKey) {
  throw new Error("Supabase server credentials are not configured for this Edge Function.");
}

const admin = createClient(supabaseUrl, serviceKey, {
  auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
});

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    const origin = req.headers.get("origin");
    if (origin !== ALLOWED_ORIGIN) return new Response("Forbidden", { status: 403 });
    return new Response("ok", { headers: corsHeaders });
  }

  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed." }, 405, { "Allow": "POST, OPTIONS" });
  }

  if (req.headers.get("origin") !== ALLOWED_ORIGIN) {
    return jsonResponse({ error: "This storefront origin is not allowed." }, 403);
  }

  const contentLength = Number(req.headers.get("content-length") || "0");
  if (contentLength > MAX_BODY_BYTES) {
    return jsonResponse({ error: "Order request is too large." }, 413);
  }

  let body: Record<string, unknown>;
  try {
    const raw = await req.text();
    if (new TextEncoder().encode(raw).byteLength > MAX_BODY_BYTES) {
      return jsonResponse({ error: "Order request is too large." }, 413);
    }
    body = JSON.parse(raw);
    if (!body || typeof body !== "object" || Array.isArray(body)) throw new Error("Invalid JSON object.");
  } catch {
    return jsonResponse({ error: "Invalid order request." }, 400);
  }

  const shopId = body.p_shop_id;
  const requestId = body.p_request_id;
  if (!isUuid(shopId) || !isUuid(requestId)) {
    return jsonResponse({ error: "Invalid order request identifiers." }, 400);
  }

  const ip = getClientIp(req);
  if (!ip) {
    return jsonResponse({ error: "Unable to verify this request. Please try again." }, 503);
  }

  try {
    const ipHash = await sha256Hex(shopId.toLowerCase() + ":" + ip);
    const { data: rateData, error: rateError } = await admin.rpc("consume_public_order_rate_limit", {
      p_shop_id: shopId,
      p_ip_hash: ipHash,
    });
    if (rateError) {
      console.error("Order rate-limit check failed:", rateError.message);
      return jsonResponse({ error: "Order service is temporarily unavailable. Please try again." }, 503);
    }

    const rate = Array.isArray(rateData) ? rateData[0] : rateData;
    if (!rate || rate.allowed !== true) {
      const retryAfter = Math.max(1, Number(rate?.retry_after_seconds) || 60);
      return jsonResponse(
        { error: "Too many order attempts from this network. Please wait and try again.", code: "RATE_LIMITED" },
        429,
        { "Retry-After": String(retryAfter) },
      );
    }

    const { data: order, error: orderError } = await admin.rpc("create_public_order", {
      p_shop_id: body.p_shop_id,
      p_customer_name: body.p_customer_name,
      p_customer_phone: body.p_customer_phone,
      p_delivery_note: body.p_delivery_note ?? null,
      p_items: body.p_items,
      p_request_id: body.p_request_id,
    });

    if (orderError) {
      console.warn("Public order rejected:", orderError.code || "unknown", orderError.message);
      return jsonResponse({ error: orderError.message || "The order could not be saved." }, 400);
    }

    const savedOrder = Array.isArray(order) ? order[0] : order;
    if (!savedOrder || !savedOrder.order_reference) {
      return jsonResponse({ error: "The order service returned an invalid response." }, 502);
    }

    return jsonResponse(savedOrder, 200);
  } catch (error) {
    console.error("Public order handler failed:", error);
    return jsonResponse({ error: "Order service is temporarily unavailable. Please try again." }, 500);
  }
});
