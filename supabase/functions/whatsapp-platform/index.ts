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

async function metaAppSecretProof(token: string): Promise<string> {
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(META_APP_SECRET),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("HMAC", key, encoder.encode(token));
  return Array.from(new Uint8Array(signature), (byte) => byte.toString(16).padStart(2, "0")).join("");
}

async function graph(path: string, token: string, method = "GET", fields: Record<string, string> = {}) {
  const url = new URL("https://graph.facebook.com/" + GRAPH_VERSION + "/" + path.replace(/^\/+/, ""));
  const headers: Record<string, string> = { Authorization: "Bearer " + token };
  const proof = await metaAppSecretProof(token);
  let body: URLSearchParams | undefined;
  if (method === "GET") {
    for (const [key, value] of Object.entries(fields)) url.searchParams.set(key, value);
    url.searchParams.set("appsecret_proof", proof);
  } else {
    headers["Content-Type"] = "application/x-www-form-urlencoded";
    body = new URLSearchParams({ ...fields, appsecret_proof: proof });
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

async function inspectMetaToken(token: string) {
  const url = new URL("https://graph.facebook.com/" + GRAPH_VERSION + "/debug_token");
  url.searchParams.set("input_token", token);
  const response = await fetch(url.toString(), {
    headers: { Authorization: "Bearer " + META_APP_ID + "|" + META_APP_SECRET },
    signal: AbortSignal.timeout(20000),
  });
  const result: any = await response.json().catch(() => ({}));
  const data = result?.data;
  if (!response.ok || result?.error || !data) {
    throw new Error("META_TOKEN_DEBUG_FAILED");
  }
  if (data.is_valid !== true || String(data.app_id || "") !== META_APP_ID) {
    throw new Error("META_TOKEN_APP_MISMATCH");
  }
  const scopes = new Set(Array.isArray(data.scopes) ? data.scopes.map(String) : []);
  if (!scopes.has("whatsapp_business_management") || !scopes.has("whatsapp_business_messaging")) {
    throw new Error("META_TOKEN_SCOPES_MISSING");
  }
  return data;
}

async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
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
    let status = await getStatus(user.id);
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
          const message = String(error);
          if (/^Error: META_190:/.test(message)) {
            const marked = await admin.rpc("whatsapp_meta_mark_token_invalid", {
              p_shop_id: status.shop_id,
              p_error_code: "190",
            });
            if (marked.error) {
              console.error("Meta token invalidation state could not be saved:", marked.error.message);
            } else {
              status = {
                ...status,
                connected: false,
                connection_status: "error",
                last_error_code: "META_TOKEN_INVALID",
                reauth_required: true,
              };
            }
          } else {
            console.warn("Could not load connected Meta catalogues:", message);
          }
        }
      }
    }
    return reply({ config: config(), status, catalogs });
  }

  if (action === "prepare_signup") {
    if (!config().configured) return reply({ error: "META_APP_NOT_CONFIGURED" }, 503);
    const status = await getStatus(user.id);
    if (!status?.shop_id) throw new Error("ACTIVE_SHOP_REQUIRED");
    const random = crypto.getRandomValues(new Uint8Array(32));
    const challenge = btoa(String.fromCharCode(...random))
      .replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
    const challengeHash = await sha256Hex(challenge);
    const { data, error } = await admin.rpc("whatsapp_meta_create_signup_challenge", {
      p_owner_id: user.id,
      p_shop_id: status.shop_id,
      p_challenge_hash: challengeHash,
    });
    if (error || data !== true) {
      const detail = String(error?.message || "");
      if (/rate limit/i.test(detail)) throw new Error("SIGNUP_CHALLENGE_RATE_LIMIT");
      throw new Error("SIGNUP_CHALLENGE_CREATE_FAILED");
    }
    return reply({ challenge, expires_in_seconds: 600 });
  }

  if (action === "complete_signup") {
    if (!config().configured) return reply({ error: "META_APP_NOT_CONFIGURED" }, 503);
    const code = String(body.code || "");
    const challenge = String(body.challenge || "");
    if (challenge.length < 40 || challenge.length > 80) {
      return reply({ error: "SIGNUP_CHALLENGE_REQUIRED" }, 400);
    }
    const signupStatus = await getStatus(user.id);
    if (!signupStatus?.shop_id) throw new Error("ACTIVE_SHOP_REQUIRED");
    const challengeHash = await sha256Hex(challenge);
    const consumed = await admin.rpc("whatsapp_meta_consume_signup_challenge", {
      p_owner_id: user.id,
      p_shop_id: signupStatus.shop_id,
      p_challenge_hash: challengeHash,
    });
    if (consumed.error || consumed.data !== true) {
      throw new Error("SIGNUP_CHALLENGE_INVALID");
    }
    const wabaId = String(body.waba_id || "");
    const phoneNumberId = String(body.phone_number_id || "");
    // Browser-supplied business_id is informational and is not independently verified by the WhatsApp scopes; do not persist it as a verified Meta asset.
    const businessId = null;
    if (
      code.length < 10 || code.length > 4096 ||
      !/^[0-9]{5,30}$/.test(wabaId) ||
      !/^[0-9]{5,30}$/.test(phoneNumberId) ||
      (businessId && !/^[0-9]{5,30}$/.test(businessId))
    ) return reply({ error: "INVALID_SIGNUP_RESPONSE" }, 400);

    const tokenData = await exchangeSignupCode(code);
    const token = String(tokenData.access_token || "");
    if (token.length < 30 || token.length > 10000) throw new Error("META_TOKEN_INVALID");

    const tokenDebug = await inspectMetaToken(token);
    const [waba, phoneResponse, permissionResponse] = await Promise.all([
      graph(wabaId, token, "GET", { fields: "id,name,ownership_type" }),
      graph(wabaId + "/phone_numbers", token, "GET", { fields: "id,display_phone_number,verified_name" }),
      graph("me/permissions", token, "GET"),
    ]);
    // Never trust the browser's selected asset IDs alone. Confirm that
    // Meta returned the exact WABA requested and that the selected phone
    // number is actually present in that WABA's phone_numbers edge.
    if (!waba || String(waba.id || "") !== wabaId) {
      throw new Error("META_WABA_ID_MISMATCH");
    }
    const phone = (phoneResponse.data || []).find((item: any) => String(item.id) === phoneNumberId);
    if (!phone || !/^[0-9]{5,30}$/.test(String(phone.id || ""))) {
      throw new Error("META_PHONE_NUMBER_NOT_IN_WABA");
    }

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

    // Validate token expiry metadata before persisting or subscribing the WABA.
    const expiryCandidates: number[] = [];
    const tokenLifetimeSeconds = Number(tokenData.expires_in);
    const debugExpiryPresent = tokenDebug.expires_at !== undefined && tokenDebug.expires_at !== null;
    const debugExpirySeconds = Number(tokenDebug.expires_at);
    if (Number.isFinite(tokenLifetimeSeconds) && tokenLifetimeSeconds > 0) {
      expiryCandidates.push(Date.now() + tokenLifetimeSeconds * 1000);
    }
    if (debugExpiryPresent && Number.isFinite(debugExpirySeconds) && debugExpirySeconds > 0) {
      expiryCandidates.push(debugExpirySeconds * 1000);
    }
    const dataAccessExpirySeconds = Number(tokenDebug.data_access_expires_at);
    if (Number.isFinite(dataAccessExpirySeconds) && dataAccessExpirySeconds > 0) {
      expiryCandidates.push(dataAccessExpirySeconds * 1000);
    }
    if (!expiryCandidates.length && !(debugExpiryPresent && Number.isFinite(debugExpirySeconds) && debugExpirySeconds === 0)) {
      throw new Error("META_TOKEN_EXPIRY_UNKNOWN");
    }
    const tokenExpiresAt = expiryCandidates.length
      ? new Date(Math.min(...expiryCandidates)).toISOString()
      : null;

    // Persist only after all Meta token, WABA, phone-number, permission and expiry checks pass.
    // Crucially, no WABA webhook subscription exists yet if this database write fails.
    const { data: connection, error: saveError } = await admin.rpc("whatsapp_store_meta_connection_guarded", {
      p_owner_id: user.id,
      p_business_id: businessId,
      p_waba_id: wabaId,
      p_phone_number_id: phoneNumberId,
      p_display_phone_number: String(phone.display_phone_number || ""),
      p_access_token: token,
      p_token_expires_at: tokenExpiresAt,
      p_catalog_status: hasCatalog ? "needs_catalog" : "missing_permissions",
      p_challenge_hash: challengeHash,
    });
    if (saveError || !connection?.shop_id) {
      console.error("Saving Meta connection failed:", saveError?.message || "No shop id");
      throw new Error("WHATSAPP_CONNECTION_STORE_FAILED");
    }

    // Coexistence metadata remains untrusted unless independently confirmed by Meta.
    try {
      const v5SessionState = await admin.rpc("whatsapp_meta_store_v5_session_state", {
        p_owner_id: user.id,
        p_is_on_biz_app: false,
        p_primary_waac_id: null,
      });
      if (v5SessionState.error || v5SessionState.data !== true) {
        console.warn("Could not persist Embedded Signup v5 coexistence state:", v5SessionState.error?.message || "not saved");
      }
    } catch (error) {
      console.warn("Embedded Signup v5 metadata persistence failed; continuing core connection:", String(error));
    }

    let selectedCatalogId: string | null = null;
    let catalogSetupError = false;
    if (hasCatalog && catalogs.length === 1) {
      try {
        const setResult = await admin.rpc("whatsapp_meta_set_catalog", {
          p_owner_id: user.id,
          p_catalog_id: catalogs[0].id,
        });
        if (setResult.error) {
          catalogSetupError = true;
          console.error("Meta catalogue selection failed after connection save:", setResult.error.message);
        } else {
          selectedCatalogId = catalogs[0].id;
        }
      } catch (error) {
        catalogSetupError = true;
        console.error("Meta catalogue selection threw after connection save:", String(error));
      }
    }

    // Subscribe only after the verified connection has been durably stored.
    // If Meta accepted the request but the response was lost, attempt an unsubscribe
    // unless this was already the same active WABA (which must not be torn down).
    try {
      await graph(wabaId + "/subscribed_apps", token, "POST", {});
    } catch (subscribeError) {
      let rollbackFailed = false;
      const sameExistingWaba = signupStatus?.connected === true &&
        String(signupStatus.waba_id || "") === wabaId;
      if (!sameExistingWaba) {
        try {
          await graph(wabaId + "/subscribed_apps", token, "DELETE");
        } catch (rollbackError) {
          rollbackFailed = true;
          console.error("Meta webhook subscription rollback failed:", String(rollbackError));
        }
      } else {
        console.warn("Kept existing same-WABA webhook subscription during reconnect recovery.");
      }

      try {
        const marked = await admin.rpc("whatsapp_meta_mark_connection_error", {
          p_owner_id: user.id,
          p_error_code: rollbackFailed
            ? "META_WEBHOOK_SUBSCRIBE_ROLLBACK_FAILED"
            : "META_WEBHOOK_SUBSCRIBE_FAILED",
        });
        if (marked.error || marked.data !== true) {
          console.error("Could not mark Meta connection as requiring recovery:", marked.error?.message || "not marked");
        }
      } catch (markError) {
        console.error("Could not persist Meta webhook failure state:", String(markError));
      }
      console.error("Meta WABA webhook subscription failed:", String(subscribeError));
      throw new Error("WHATSAPP_WEBHOOK_SUBSCRIPTION_FAILED");
    }

    // Nothing after successful subscription is allowed to invalidate the connection.
    // Catalogue sync is best-effort and cannot roll back a working WhatsApp connection.
    if (selectedCatalogId) {
      const sync = await triggerCatalogSync(connection.shop_id).catch((error) => ({ error: String(error) }));
      return reply({
        connected: true,
        connection,
        catalogs,
        selected_catalog_id: selectedCatalogId,
        catalog_sync: sync,
        catalog_setup_error: catalogSetupError,
        permissions: { catalog_management: true },
      });
    }

    return reply({
      connected: true,
      connection,
      catalogs,
      catalog_setup_error: catalogSetupError,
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
    if (!status?.shop_id) return reply({ disconnected: true });
    // A partially populated or invalidated connection must still be cleared locally.
    // Only attempt Meta unsubscribe when both the WABA id and a usable token exist.
    if (status.waba_id) {
      const tokenResult = await admin.rpc("whatsapp_get_meta_token", { p_shop_id: status.shop_id });
      if (!tokenResult.error && tokenResult.data) {
        try {
          await graph(status.waba_id + "/subscribed_apps", String(tokenResult.data), "DELETE");
        } catch (error) {
          console.warn("Meta WABA unsubscribe failed:", String(error));
        }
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
    if (message.includes("ACTIVE_SHOP_REQUIRED")) return reply({ error: "Kwanza tengeneza na uwashe duka lako kabla ya kuunganisha WhatsApp." }, 400);
    if (message.includes("SIGNUP_CHALLENGE_RATE_LIMIT")) return reply({ error: "Umejaribu kuanzisha muunganisho mara nyingi. Subiri dakika chache kisha ujaribu tena." }, 429);
    if (message.includes("SIGNUP_CHALLENGE_INVALID") || message.includes("SIGNUP_CHALLENGE_REQUIRED")) return reply({ error: "Hatua ya usalama wa muunganisho imeisha au imetumika. Anza kuunganisha WhatsApp upya." }, 400);
    if (message.includes("Signup authorization expired or invalidated")) return reply({ error: "Muunganisho huu ulisitishwa au muda wake umeisha. Anza kuunganisha WhatsApp upya." }, 409);
    if (message.includes("already connected to another shop")) return reply({ error: "Namba hii ya WhatsApp tayari imeunganishwa na duka jingine. Ondoa muunganisho wa zamani kwanza." }, 409);
    if (message.includes("SIGNUP_CHALLENGE_CREATE_FAILED")) return reply({ error: "Imeshindikana kuanzisha hatua salama ya kuunganisha WhatsApp. Jaribu tena." }, 503);
    if (message.includes("META_APP_NOT_CONFIGURED")) return reply({ error: "Meta App ID, App Secret na Embedded Signup Config ID hazijawekwa kwenye Supabase secrets." }, 503);
    if (message.includes("META_10:") || message.includes("META_190:")) return reply({ error: "Meta imekataa msimbo au tokeni. Anza tena kuunganisha WhatsApp." }, 400);
    if (message.includes("META_TOKEN_DEBUG_FAILED")) return reply({ error: "Meta imeshindwa kuthibitisha tokeni. Jaribu kuunganisha tena." }, 400);
    if (message.includes("META_TOKEN_EXPIRY_UNKNOWN")) return reply({ error: "Meta haijatoa taarifa ya muda wa uhalali wa tokeni. Unganisha tena baada ya kuhakiki usanidi wa Meta." }, 400);
    if (message.includes("META_TOKEN_APP_MISMATCH")) return reply({ error: "Tokeni haijatolewa kwa Meta App inayotumika na Khan Digital." }, 403);
    if (message.includes("META_TOKEN_SCOPES_MISSING")) return reply({ error: "Tokeni haina ruhusa zote zinazohitajika za WhatsApp Business." }, 403);
    if (message.includes("META_WHATSAPP_PERMISSIONS_MISSING")) return reply({ error: "Meta haijatoa ruhusa za WhatsApp Business Management na Messaging kwa app hii." }, 403);
    if (message.includes("META_PHONE_NUMBER_NOT_IN_WABA")) return reply({ error: "Namba iliyochaguliwa haipo kwenye WhatsApp Business Account iliyounganishwa." }, 400);
    console.error("WhatsApp platform request failed:", message);
    return reply({ error: "Muunganisho umeshindikana. Hakiki Meta App Review, ruhusa na usanidi wa seva." }, 500);
  }
});
