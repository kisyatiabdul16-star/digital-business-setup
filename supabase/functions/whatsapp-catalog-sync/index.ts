import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const APP_ORIGIN = "https://kisyatiabdul16-star.github.io";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL") || "";
function readServiceKey() {
  // Match the credential name already used by the production WhatsApp webhook.
  const khanKey = Deno.env.get("KHAN_SUPABASE_SERVICE_ROLE_KEY");
  if (khanKey) return khanKey;
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (legacy) return legacy;
  const raw = Deno.env.get("SUPABASE_SECRET_KEYS");
  if (raw) {
    try {
      const keys = JSON.parse(raw);
      if (keys.default) return keys.default;
    } catch {
      // No credential is exposed to the browser.
    }
  }
  return "";
}
const SERVICE_KEY = readServiceKey();
const GRAPH_VERSION = Deno.env.get("META_GRAPH_API_VERSION") || "v27.0";
const admin = createClient(SUPABASE_URL, SERVICE_KEY, {
  auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
});

function response(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Access-Control-Allow-Origin": APP_ORIGIN,
      "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
      "Access-Control-Allow-Methods": "POST, OPTIONS",
      "Vary": "Origin",
    },
  });
}

async function graph(path: string, token: string, method: string, params: Record<string, string> = {}) {
  const url = new URL("https://graph.facebook.com/" + GRAPH_VERSION + "/" + path.replace(/^\/+/, ""));
  const headers: Record<string, string> = { Authorization: "Bearer " + token };
  let body: URLSearchParams | undefined;
  if (method === "GET") {
    for (const [key, value] of Object.entries(params)) url.searchParams.set(key, value);
  } else if (Object.keys(params).length) {
    headers["Content-Type"] = "application/x-www-form-urlencoded";
    body = new URLSearchParams(params);
  }
  const result = await fetch(url.toString(), {
    method,
    headers,
    body,
    signal: AbortSignal.timeout(20000),
  });
  const data: any = await result.json().catch(() => ({}));
  if (!result.ok || data?.error) {
    const code = String(data?.error?.code || result.status);
    const message = String(data?.error?.message || "Meta request failed");
    throw new Error("META_" + code + ":" + message.slice(0, 180));
  }
  return data;
}

function priceInMinorUnits(value: unknown): string {
  const amount = Number(value);
  if (!Number.isFinite(amount) || amount <= 0 || amount > 999999999999.99) {
    throw new Error("invalid_product_price");
  }
  return String(Math.round(amount * 100));
}

function productUrl(slug: string, id: string) {
  return "https://kisyatiabdul16-star.github.io/digital-business-setup/store.html?shop=" +
    encodeURIComponent(slug) + "#product-" + encodeURIComponent(id);
}

async function processShop(shopId: string, maxJobs = 20) {
  const { data: jobs, error: claimError } = await admin.rpc("whatsapp_claim_catalog_sync_jobs", {
    p_shop_id: shopId,
    p_limit: maxJobs,
  });
  if (claimError) throw new Error("catalog_queue_claim_failed");
  const rows: any[] = Array.isArray(jobs) ? jobs : [];
  if (!rows.length) return { processed: 0, synced: 0, failed: 0 };

  const { data: token, error: tokenError } = await admin.rpc("whatsapp_get_meta_token", {
    p_shop_id: shopId,
  });
  if (tokenError || !token) throw new Error("catalog_token_unavailable");

  async function processJob(job: any): Promise<boolean> {
    try {
      if (job.operation === "delete") {
        if (job.product_item_id) await graph(String(job.product_item_id), String(token), "DELETE");
        const { data: staleVariants } = await admin.schema("private")
          .from("whatsapp_catalog_variant_items")
          .select("variant_id,product_item_id")
          .eq("shop_id", shopId)
          .eq("product_id", job.product_id);
        for (const stale of staleVariants || []) {
          await graph(String(stale.product_item_id), String(token), "DELETE");
        }
        const { error: removeVariantMappingsError } = await admin.schema("private")
          .from("whatsapp_catalog_variant_items")
          .delete()
          .eq("shop_id", shopId)
          .eq("product_id", job.product_id);
        if (removeVariantMappingsError) throw new Error("variant_catalog_mapping_delete_failed");
        const finalized = await admin.rpc("whatsapp_finish_catalog_sync_job", {
          p_job_id: job.job_id,
          p_success: true,
          p_product_item_id: null,
          p_error_code: null,
        });
        if (finalized.error) throw new Error("catalog_delete_finalize_failed");
        return true;
      }

      const product = job.product_snapshot || {};
      if (!product.image_url || !/^https:\/\//i.test(String(product.image_url))) {
        throw new Error("product_image_required");
      }
      if (!product.name || !product.currency || !product.shop_slug) {
        throw new Error("product_data_incomplete");
      }

      const values: Record<string, string> = {
        retailer_id: String(job.product_id),
        name: String(product.name).slice(0, 200),
        description: String(product.description || "").slice(0, 5000),
        image_url: String(product.image_url),
        price: priceInMinorUnits(product.price),
        currency: String(product.currency).toUpperCase(),
        availability: product.is_available && !(Array.isArray(product.variants) && product.variants.length > 0) ? "in stock" : "out of stock",
        condition: "new",
        category: String(product.category || "General").slice(0, 750),
        product_type: String(product.category || "General").slice(0, 750),
        url: productUrl(String(product.shop_slug), String(job.product_id)),
        allow_upsert: "true",
        visibility: "published",
      };

      const saved = await graph(String(job.catalog_id) + "/products", String(token), "POST", values);
      const productItemId = String(saved.id || job.product_item_id || "");
      if (!productItemId) throw new Error("meta_product_item_id_missing");

      const activeVariants: any[] = Array.isArray(product.variants) ? product.variants : [];
      const activeVariantIds = new Set(activeVariants.map((variant: any) => String(variant.id)));
      const { data: existingVariantMappings, error: existingVariantMappingsError } = await admin.schema("private")
        .from("whatsapp_catalog_variant_items")
        .select("variant_id,product_item_id")
        .eq("shop_id", shopId)
        .eq("product_id", job.product_id);
      if (existingVariantMappingsError) throw new Error("variant_catalog_mapping_lookup_failed");

      const nextVariantMappings: any[] = [];
      for (const variant of activeVariants) {
        const variantId = String(variant.id || "");
        if (!/^[0-9a-f-]{36}$/i.test(variantId) || !variant.name) {
          throw new Error("variant_catalog_data_invalid");
        }
        const attributes = variant.attributes && typeof variant.attributes === "object" && !Array.isArray(variant.attributes)
          ? variant.attributes : {};
        const variantValues: Record<string, string> = {
          retailer_id: variantId,
          retailer_product_group_id: String(job.product_id),
          additional_variant_attributes: JSON.stringify(attributes),
          name: (String(product.name) + " - " + String(variant.name)).slice(0, 200),
          description: String(product.description || "").slice(0, 5000),
          image_url: String(product.image_url),
          price: priceInMinorUnits(variant.price ?? product.price),
          currency: String(product.currency).toUpperCase(),
          availability: product.is_available && (!variant.stock_tracked || Number(variant.available_stock || 0) > 0) ? "in stock" : "out of stock",
          condition: "new",
          category: String(product.category || "General").slice(0, 750),
          product_type: String(product.category || "General").slice(0, 750),
          url: productUrl(String(product.shop_slug), String(job.product_id)).replace("#product-" + String(job.product_id), "&variant=" + encodeURIComponent(variantId) + "#product-" + String(job.product_id)),
          allow_upsert: "true",
          visibility: "published",
        };
        for (const key of ["color", "size", "pattern", "material"]) {
          const value = attributes[key];
          if (typeof value === "string" && value.trim()) variantValues[key] = value.trim().slice(0, 100);
        }
        const variantSaved = await graph(String(job.catalog_id) + "/products", String(token), "POST", variantValues);
        const variantItemId = String(variantSaved.id || "");
        if (!variantItemId) throw new Error("meta_variant_item_id_missing");
        const variantHash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify(variantValues)));
        const hashHex = Array.from(new Uint8Array(variantHash)).map((byte) => byte.toString(16).padStart(2, "0")).join("");
        nextVariantMappings.push({
          shop_id: shopId,
          product_id: job.product_id,
          variant_id: variantId,
          catalog_id: String(job.catalog_id),
          product_item_id: variantItemId,
          retailer_id: variantId,
          synced_hash: hashHex,
          synced_at: new Date().toISOString(),
        });
      }

      for (const oldMapping of existingVariantMappings || []) {
        if (activeVariantIds.has(String(oldMapping.variant_id))) continue;
        await graph(String(oldMapping.product_item_id), String(token), "DELETE");
        const { error: staleDeleteError } = await admin.schema("private")
          .from("whatsapp_catalog_variant_items")
          .delete()
          .eq("shop_id", shopId)
          .eq("variant_id", oldMapping.variant_id);
        if (staleDeleteError) throw new Error("stale_variant_catalog_mapping_delete_failed");
      }
      if (nextVariantMappings.length) {
        const { error: variantMappingError } = await admin.schema("private")
          .from("whatsapp_catalog_variant_items")
          .upsert(nextVariantMappings, { onConflict: "shop_id,variant_id" });
        if (variantMappingError) throw new Error("variant_catalog_mapping_save_failed");
      }

      const finalized = await admin.rpc("whatsapp_finish_catalog_sync_job", {
        p_job_id: job.job_id,
        p_success: true,
        p_product_item_id: productItemId,
        p_error_code: null,
      });
      if (finalized.error) throw new Error("catalog_product_finalize_failed");
      return true;
    } catch (error) {
      const rawError = String(error);
      const code = rawError.includes("product_image_required")
        ? "product_image_required"
        : rawError.replace(/^Error: /, "").slice(0, 80);
      const finalized = await admin.rpc("whatsapp_finish_catalog_sync_job", {
        p_job_id: job.job_id,
        p_success: false,
        p_product_item_id: null,
        p_error_code: code,
      });
      if (finalized.error) console.error("Could not mark catalogue job failed:", finalized.error.message);
      return false;
    }
  }

  let nextIndex = 0;
  let synced = 0;
  let failed = 0;
  const workerCount = Math.min(5, rows.length);
  await Promise.all(Array.from({ length: workerCount }, async () => {
    while (true) {
      const currentIndex = nextIndex++;
      if (currentIndex >= rows.length) return;
      if (await processJob(rows[currentIndex])) synced++;
      else failed++;
    }
  }));

  return { processed: rows.length, synced, failed };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    if (req.headers.get("origin") !== APP_ORIGIN) return new Response("Forbidden", { status: 403 });
    return new Response("ok", {
      headers: {
        "Access-Control-Allow-Origin": APP_ORIGIN,
        "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
        "Access-Control-Allow-Methods": "POST, OPTIONS",
        "Vary": "Origin",
      },
    });
  }
  if (req.method !== "POST") return response({ error: "Method not allowed." }, 405);
  const requestOrigin = req.headers.get("origin");
  if (requestOrigin && requestOrigin !== APP_ORIGIN) return response({ error: "Origin is not allowed." }, 403);
  if (!SERVICE_KEY) return response({ error: "Server credentials are not configured." }, 503);

  const bearer = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  if (!bearer) return response({ error: "Authentication required." }, 401);
  let body: any;
  try {
    const raw = await req.text();
    if (new TextEncoder().encode(raw).byteLength > 4000) return response({ error: "Request too large." }, 413);
    body = JSON.parse(raw);
  } catch {
    return response({ error: "Invalid request." }, 400);
  }

  let shopId = "";
  let internal = false;
  if (bearer === SERVICE_KEY) {
    internal = true;
    shopId = String(body.shop_id || "");
    if (!/^[0-9a-f-]{36}$/i.test(shopId)) return response({ error: "Invalid shop id." }, 400);
  } else {
    const { data, error } = await admin.auth.getUser(bearer);
    if (error || !data.user) return response({ error: "Authentication required." }, 401);
    const { data: status, error: statusError } = await admin.rpc("whatsapp_meta_connection_status", {
      p_owner_id: data.user.id,
    });
    if (statusError || !status?.shop_id) return response({ error: "Connect your shop WhatsApp number first." }, 400);
    shopId = String(status.shop_id);
  }

  try {
    const result = await processShop(shopId, 20);
    return response({ success: true, internal, shop_id: shopId, ...result });
  } catch (error) {
    console.error("WhatsApp catalog sync worker failed:", String(error));
    return response({ error: "Catalogue sync haijakamilika. Hakiki ruhusa za Meta na picha za bidhaa." }, 503);
  }
});
