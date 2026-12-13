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
      if (keys.default) return keys.default;
    } catch {
      // Use only a platform-injected server credential.
    }
  }
  return "";
}

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") || "";
const SERVICE_KEY = readSecretKey();
const META_APP_ID = Deno.env.get("META_APP_ID") || "";
const META_APP_SECRET = Deno.env.get("META_APP_SECRET") || "";
const META_CONFIG_ID = Deno.env.get("META_EMBEDDED_SIGNUP_CONFIG_ID") || "";
const GRAPH_VERSION = Deno.env.get("META_GRAPH_API_VERSION") || "v27.0";
const admin = createClient(SUPABASE_URL, SERVICE_KEY, {
  auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
});

function config() {
  return {
    configured: Boolean(META_APP_ID && META_APP_SECRET && META_CONFIG_ID && SERVICE_KEY),
    appId: META_APP_ID || null,
    configId: META_CONFIG_ID || null,
    graphVersion: GRAPH_VERSION,
    prerequisites: {
      appId: Boolean(META_APP_ID),
      appSecret: Boolean(META_APP_SECRET),
      embeddedSignupConfig: Boolean(META_CONFIG_ID),
      serverCredential: Boolean(SERVICE_KEY),
    },
  };
}

async function requireUser(req: Request) {
  const bearer = (req.headers.get("authorization") || "").match(/^Bearer\s+(.+)$/i)?.[1];
  if (!bearer || bearer.length < 20) throw new Error("AUTH_REQUIRED");
  const { data, error } = await admin.auth.getUser(bearer);
  if (error || !data.user) throw new Error("AUTH_REQUIRED");
  return data.user;
}

async function graph(path: string, token: string, method = "GET", fields: Record<string, string> = {}) {
  const url = new URL("https://graph.facebook.com/" + GRAPH_VERSION + "/" + path.replace(/^\/+/, ""));
  const headers: Record<string, string> = { Authorization: "Bearer " + token };
  let body: URLSearchParams | undefined;
  if (method === "GET") {
    for (const [key, value] of Object.entries(fields)) url.searchParams.set(key, value);
  } else {
    headers["Content-Type"] = "application/x-www-form-urlencoded";
    body = new URLSearchParams(fields);
  }
  const response = await fetch(url.toString(), {
    method,
    headers,
    body,
    signal: AbortSignal.timeout(20000),
  });
  const data: any = await response.json().catch(() => ({}));
  if (!response.ok || data?.error) {
    const code = String(data?.error?.code || response.status);
    const message = String(data?.error?.message || "Meta API request failed");
    throw new Error("META_" + code + ":" + message.slice(0, 220));
  }
  return data;
}

async function exchangeSignupCode(code: string) {
  const url = new URL("https://graph.facebook.com/" + GRAPH_VERSION + "/oauth/access_token");
  url.searchParams.set("client_id", META_APP_ID);
  url.searchParams.set("client_secret", META_APP_SECRET);
  url.searchParams.set("code", code);
  const response = await fetch(url.toString(), { signal: AbortSignal.timeout(20000) });
  const data: any = await response.json().catch(() => ({}));
  if (!response.ok || data?.error || !data?.access_token) {
    const codeValue = String(data?.error?.code || response.status);
    throw new Error("META_" + codeValue + ":" + String(data?.error?.message || "OAuth code exchange failed").slice(0, 220));
  }
  return data;
}

async function getStatus(ownerId: string) {
  const { data, error } = await admin.rpc("whatsapp_meta_connection_status", {
    p_owner_id: ownerId,
  });
  if (error) throw new Error("CONNECTION_STATUS_FAILED");
  return data;
}

async function triggerCatalogSync(shopId: string) {
  const url = SUPABASE_URL + "/functions/v1/whatsapp-catalog-sync";
  const response = await fetch(url, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Authorization": "Bearer " + SERVICE_KEY,
      "apikey": SERVICE_KEY,
    },
    body: JSON.stringify({ shop_id: shopId, source: "platform" }),
    signal: AbortSignal.timeout(55000),
  });
  const result = await response.json().catch(() => ({}));
  if (!response.ok) throw new Error("CATALOG_SYNC_FAILED");
  return result;
}

async function handle(req: Request) {
  const user = await requireUser(req);
  const raw = await req.text();
  if (new TextEncoder().encode(raw).byteLength > 12000) return reply({ error: "Request too large." }, 413);
  let body: any;
  try {
    body = JSON.parse(raw);
  } catch {
    return reply({ error: "Invalid JSON." }, 400);
  }
  if (!body || typeof body !== "object" || Array.isArray(body)) return reply({ error: "Invalid request." }, 400);

  const action = body.action;

  if (action === "config" || action === "status") {
    const status = await getStatus(user.id);
    let catalogs: Array<{id:string;name:string}> = [];
    if (status?.connected && status?.shop_id && status?.waba_id) {
      const tokenResult = await admin.rpc("whatsapp_get_meta_token", { p_shop_id: status.shop_id });
      if (!tokenResult.error && tokenResult.data && config().configured) {
        try {
          const result = await graph(status.waba_id + "/product_catalogs", String(tokenResult.data), "GET");
          catalogs = (result.data || []).map((item:any) => ({
            id:String(item.id), name:String(item.name || "WhatsApp catalogue")
          }));
        } catch (error) {
          console.warn("Could not load connected Meta catalogues:", String(error));
        }
      }
    }
    return reply({ config: config(), status, catalogs });
  }

  if (action === "complete_signup") {
    if (!config().configured) return reply({ error: "META_APP_NOT_CONFIGURED" }, 503);
    const code = String(body.code || "");
    const wabaId = String(body.waba_id || "");
    const phoneNumberId = String(body.phone_number_id || "");
    const businessId = body.business_id ? String(body.business_id) : null;
    if (
      code.length < 10 || code.length > 4096 ||
      !/^[0-9]{5,30}$/.test(wabaId) ||
      !/^[0-9]{5,30}$/.test(phoneNumberId) ||
      (businessId && !/^[0-9]{5,30}$/.test(businessId))
    ) return reply({ error: "INVALID_SIGNUP_RESPONSE" }, 400);

    const tokenData = await exchangeSignupCode(code);
    const token = String(tokenData.access_token || "");
    if (token.length < 30 || token.length > 10000) throw new Error("META_TOKEN_INVALID");

    const [waba, phoneResponse, permissionResponse] = await Promise.all([
      graph(wabaId, token, "GET", { fields: "id,name,ownership_type" }),
      graph(wabaId + "/phone_numbers", token, "GET", { fields: "id,display_phone_number,verified_name" }),
      graph("me/permissions", token, "GET"),
    ]);
    const phone = (phoneResponse.data || []).find((item: any) => String(item.id) === phoneNumberId);
    if (!phone) throw new Error("META_PHONE_NUMBER_NOT_IN_WABA");

    const granted = new Set((permissionResponse.data || [])
      .filter((item: any) => item.status === "granted")
      .map((item: any) => String(item.permission)));
    const hasCore = granted.has("whatsapp_business_management") && granted.has("whatsapp_business_messaging");
    const hasCatalog = granted.has("catalog_management");
    if (!hasCore) throw new Error("META_WHATSAPP_PERMISSIONS_MISSING");

    let catalogs: Array<{ id: string; name: string }> = [];
    if (hasCatalog) {
      const catalogResponse = await graph(wabaId + "/product_catalogs", token, "GET").catch((error) => {
        console.warn("Catalog listing requires additional approval or configuration:", String(error));
        return { data: [] };
      });
      catalogs = (catalogResponse.data || []).map((item: any) => ({
        id: String(item.id),
        name: String(item.name || "WhatsApp catalogue"),
      }));
    }

    // Subscribe the Meta app to this WABA's webhook events.
    await graph(wabaId + "/subscribed_apps", token, "POST", {});
    const tokenExpiresAt = tokenData.expires_in
      ? new Date(Date.now() + Number(tokenData.expires_in) * 1000).toISOString()
      : null;

    const prepared = await admin.rpc("whatsapp_meta_prepare_reconnect", {
      p_owner_id: user.id,
      p_waba_id: wabaId,
      p_phone_number_id: phoneNumberId,
    });
    if (prepared.error) throw new Error("WHATSAPP_RECONNECT_PREPARE_FAILED");

    const { data: connection, error: saveError } = await admin.rpc("whatsapp_store_meta_connection", {
      p_owner_id: user.id,
      p_business_id: businessId,
      p_waba_id: wabaId,
      p_phone_number_id: phoneNumberId,
      p_display_phone_number: String(phone.display_phone_number || ""),
      p_access_token: token,
      p_token_expires_at: tokenExpiresAt,
      p_catalog_status: hasCatalog ? "needs_catalog" : "missing_permissions",
    });
    if (saveError || !connection?.shop_id) {
      console.error("Saving Meta connection failed:", saveError?.message || "No shop id");
      throw new Error("WHATSAPP_CONNECTION_STORE_FAILED");
    }

    const v5SessionState = await admin.rpc("whatsapp_meta_store_v5_session_state", {
      p_owner_id: user.id,
      p_is_on_biz_app: body.is_on_biz_app === true,
      p_primary_waac_id: body.primary_waac_id ? String(body.primary_waac_id) : null,
    });
    if (v5SessionState.error || v5SessionState.data !== true) {
      console.warn("Could not persist Embedded Signup v5 coexistence state:", v5SessionState.error?.message || "not saved");
    }

    if (hasCatalog && catalogs.length === 1) {
      const setResult = await admin.rpc("whatsapp_meta_set_catalog", {
        p_owner_id: user.id,
        p_catalog_id: catalogs[0].id,
      });
      if (setResult.error) throw new Error("WHATSAPP_CATALOG_AUTOSELECT_FAILED");
      const sync = await triggerCatalogSync(connection.shop_id).catch((error) => ({ error: String(error) }));
      return reply({
        connected: true,
        connection,
        catalogs,
        selected_catalog_id: catalogs[0].id,
        catalog_sync: sync,
        permissions: { catalog_management: true },
      });
    }

    return reply({
      connected: true,
      connection,
      catalogs,
      permissions: { catalog_management: hasCatalog },
      requires_catalog_selection: hasCatalog && catalogs.length > 1,
      requires_catalog_creation: hasCatalog && catalogs.length === 0,
    });
  }

  if (action === "set_catalog") {
    if (!config().configured) return reply({ error: "META_APP_NOT_CONFIGURED" }, 503);
    const catalogId = String(body.catalog_id || "");
    if (!/^[0-9]{5,30}$/.test(catalogId)) return reply({ error: "INVALID_CATALOG_ID" }, 400);
    const status = await getStatus(user.id);
    if (!status?.shop_id || !status?.waba_id) throw new Error("WHATSAPP_CONNECTION_REQUIRED");
    const tokenResult = await admin.rpc("whatsapp_get_meta_token", { p_shop_id: status.shop_id });
    if (tokenResult.error || !tokenResult.data) throw new Error("WHATSAPP_TOKEN_UNAVAILABLE");
    const token = String(tokenResult.data);
    const catalogResponse = await graph(status.waba_id + "/product_catalogs", token, "GET");
    const alreadyConnected = (catalogResponse.data || []).some((item: any) => String(item.id) === catalogId);
    if (!alreadyConnected) {
      await graph(status.waba_id + "/product_catalogs", token, "POST", { catalog_id: catalogId });
    }
    const setResult = await admin.rpc("whatsapp_meta_set_catalog", {
      p_owner_id: user.id,
      p_catalog_id: catalogId,
    });
    if (setResult.error) throw new Error("WHATSAPP_CATALOG_SELECT_FAILED");
    const sync = await triggerCatalogSync(status.shop_id);
    return reply({ catalog: setResult.data, sync });
  }

  if (action === "sync") {
    const status = await getStatus(user.id);
    if (!status?.shop_id) throw new Error("WHATSAPP_CONNECTION_REQUIRED");
    return reply({ sync: await triggerCatalogSync(status.shop_id) });
  }

  if (action === "disconnect") {
    const status = await getStatus(user.id);
    if (!status?.shop_id || !status?.waba_id) return reply({ disconnected: true });
    const tokenResult = await admin.rpc("whatsapp_get_meta_token", { p_shop_id: status.shop_id });
    if (!tokenResult.error && tokenResult.data) {
      try {
        await graph(status.waba_id + "/subscribed_apps", String(tokenResult.data), "DELETE");
      } catch (error) {
        console.warn("Meta WABA unsubscribe failed:", String(error));
      }
    }
    const { data, error } = await admin.rpc("whatsapp_meta_disconnect", { p_owner_id: user.id });
    if (error || data !== true) throw new Error("WHATSAPP_DISCONNECT_FAILED");
    return reply({ disconnected: true });
  }

  return reply({ error: "Unsupported action." }, 400);
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    if (req.headers.get("origin") !== APP_ORIGIN) return new Response("Forbidden", { status: 403 });
    return new Response("ok", { headers: CORS });
  }
  if (req.method !== "POST") return reply({ error: "Method not allowed." }, 405);
  if (req.headers.get("origin") !== APP_ORIGIN) return reply({ error: "Origin is not allowed." }, 403);
  try {
    return await handle(req);
  } catch (error) {
    const message = String(error);
    if (message.includes("AUTH_REQUIRED")) return reply({ error: "Ingia kwenye akaunti yako ya Khan Digital kwanza." }, 401);
    if (message.includes("META_APP_NOT_CONFIGURED")) return reply({ error: "Meta App ID, App Secret na Embedded Signup Config ID hazijawekwa kwenye Supabase secrets." }, 503);
    if (message.includes("META_10:") || message.includes("META_190:")) return reply({ error: "Meta imekataa msimbo au tokeni. Anza tena kuunganisha WhatsApp." }, 400);
    if (message.includes("META_WHATSAPP_PERMISSIONS_MISSING")) return reply({ error: "Meta haijatoa ruhusa za WhatsApp Business Management na Messaging kwa app hii." }, 403);
    if (message.includes("META_PHONE_NUMBER_NOT_IN_WABA")) return reply({ error: "Namba iliyochaguliwa haipo kwenye WhatsApp Business Account iliyounganishwa." }, 400);
    console.error("WhatsApp platform request failed:", message);
    return reply({ error: "Muunganisho umeshindikana. Hakiki Meta App Review, ruhusa na usanidi wa seva." }, 500);
  }
});
