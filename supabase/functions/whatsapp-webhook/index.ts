import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const encoder = new TextEncoder();

function jsonResponse(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8" },
  });
}

function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (value) => value.toString(16).padStart(2, "0")).join("");
}

async function sha256(value: string | Uint8Array): Promise<string> {
  const bytes = typeof value === "string" ? encoder.encode(value) : value;
  return hex(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)));
}

async function hmac(secret: string, value: string | Uint8Array): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const bytes = typeof value === "string" ? encoder.encode(value) : value;
  return hex(new Uint8Array(await crypto.subtle.sign("HMAC", key, bytes)));
}

function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let mismatch = 0;
  for (let i = 0; i < a.length; i++) mismatch |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return mismatch === 0;
}

function cleanText(value: string): string {
  return value.normalize("NFKC").trim().replace(/\s+/g, " ").slice(0, 500);
}

function parseVariantAttributes(value: string): Record<string, string> {
  const result: Record<string, string> = {};
  const input = value.trim();
  if (!input) return result;
  for (const entry of input.split(/[;,]/)) {
    const parts = entry.split("=");
    if (parts.length !== 2) throw new Error("Tumia sifa kwa muundo key=value, mfano size=Large,color=Blue.");
    const key = parts[0].trim().toLowerCase().replace(/\s+/g, "_");
    const val = parts[1].trim();
    if (!/^[a-z][a-z0-9_]{0,39}$/.test(key) || !val || val.length > 80) {
      throw new Error("Sifa ya variant si sahihi. Mfano: size=Large,color=Blue.");
    }
    result[key] = val;
  }
  return result;
}

function randomNumericCode(digits: number): string {
  const bytes = new Uint32Array(1);
  crypto.getRandomValues(bytes);
  const min = Math.pow(10, digits - 1);
  const max = Math.pow(10, digits);
  return String(min + (bytes[0] % (max - min)));
}

const supabaseUrl = Deno.env.get("SUPABASE_URL");
const secretKeysRaw = Deno.env.get("SUPABASE_SECRET_KEYS");
const legacyServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
let serviceKey = legacyServiceKey;

if (!serviceKey && secretKeysRaw) {
  try {
    const keys = JSON.parse(secretKeysRaw);
    serviceKey = keys.default || "";
  } catch {
    // Use only the platform-injected fallback when the secret map is unavailable.
  }
}

if (!supabaseUrl || !serviceKey) {
  throw new Error("Supabase server credentials are not configured.");
}

const admin = createClient(supabaseUrl, serviceKey, {
  auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
});

const verifyToken = Deno.env.get("WHATSAPP_VERIFY_TOKEN") || "";
const appSecret = Deno.env.get("META_APP_SECRET") || Deno.env.get("WHATSAPP_APP_SECRET") || "";
const accessToken = Deno.env.get("WHATSAPP_ACCESS_TOKEN") || "";
const assistantPhoneNumberId = Deno.env.get("WHATSAPP_PHONE_NUMBER_ID") || "";
const senderHashSecret = Deno.env.get("WHATSAPP_SENDER_HASH_SECRET") || "";
const graphVersion = Deno.env.get("META_GRAPH_API_VERSION") || Deno.env.get("WHATSAPP_GRAPH_API_VERSION") || "v27.0";
const assistantDisplayNumber = Deno.env.get("WHATSAPP_ASSISTANT_DISPLAY_NUMBER") || "";


async function handleMerchantGraphFailure(phoneNumberId: string, response: Response, label: string): Promise<void> {
  const detail = await response.text().catch(() => "");
  let metaErrorCode = "";
  try {
    const parsed = JSON.parse(detail);
    metaErrorCode = String(parsed?.error?.code ?? "");
  } catch {
    // Only structured Meta error codes are trusted.
  }
  if (metaErrorCode === "190") {
    try {
      const connectionResult = await admin.rpc("whatsapp_get_meta_webhook_connection", {
        p_phone_number_id: phoneNumberId,
      });
      const shopId = connectionResult.data?.shop_id;
      if (!connectionResult.error && shopId) {
        const invalidated = await admin.rpc("whatsapp_meta_mark_token_invalid", {
          p_shop_id: shopId,
          p_error_code: "190",
        });
        if (invalidated.error) console.error("WhatsApp token invalidation failed:", invalidated.error.message);
      }
    } catch (error) {
      console.error("WhatsApp token invalidation attempt failed:", String(error));
    }
  }
  console.error(label + ":", response.status, "meta_error_code=" + (metaErrorCode || "unknown"));
}

async function graphRequestUrl(path: string, token: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(appSecret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("HMAC", key, encoder.encode(token));
  const proof = hex(new Uint8Array(signature));
  const url = new URL("https://graph.facebook.com/" + path.replace(/^\/+/, ""));
  url.searchParams.set("appsecret_proof", proof);
  return url.toString();
}

async function sendText(recipient: string, body: string): Promise<void> {
  if (!accessToken || !assistantPhoneNumberId || !/^v[0-9]+\.[0-9]+$/.test(graphVersion)) {
    throw new Error("whatsapp_sender_not_configured");
  }

  // WhatsApp text messages have a bounded body size. Split long command
  // directories on line boundaries so merchants receive every command.
  const chunks: string[] = [];
  let current = "";
  for (const line of body.split("\n")) {
    const pieces = line.length > 3500
      ? line.match(/[\s\S]{1,3500}/g) || [line]
      : [line];
    for (const piece of pieces) {
      const candidate = current ? current + "\n" + piece : piece;
      if (candidate.length > 3500 && current) {
        chunks.push(current);
        current = piece;
      } else {
        current = candidate;
      }
    }
  }
  if (current || chunks.length === 0) chunks.push(current);

  for (const chunk of chunks) {
    const response = await fetch(
      await graphRequestUrl(graphVersion + "/" + assistantPhoneNumberId + "/messages", accessToken),
      {
        method: "POST",
        headers: {
          "Authorization": "Bearer " + accessToken,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          messaging_product: "whatsapp",
          recipient_type: "individual",
          to: recipient,
          type: "text",
          text: { preview_url: false, body: chunk },
        }),
        signal: AbortSignal.timeout(20000),
      },
    );

    if (!response.ok) {
      const detail = await response.text().catch(() => "");
      console.error("WhatsApp send failed:", response.status, detail.slice(0, 400));
      throw new Error("whatsapp_send_failed");
    }
  }
}

function money(value: unknown, currency = "TZS"): string {
  return Number(value || 0).toLocaleString("en-US", {
    minimumFractionDigits: 0,
    maximumFractionDigits: 2,
  }) + " " + currency;
}

function statusText(value: string, language: "sw" | "en" = "sw"): string {
  const labels: Record<string, Record<string, string>> = {
    pending: { sw: "Inasubiri", en: "Pending" },
    confirmed: { sw: "Imethibitishwa", en: "Confirmed" },
    completed: { sw: "Imekamilika", en: "Completed" },
    cancelled: { sw: "Imeghairiwa", en: "Cancelled" },
  };
  return labels[value]?.[language] || value;
}

async function triggerCatalogSync(shopId: string): Promise<void> {
  if (!serviceKey) return;
  try {
    await fetch(supabaseUrl + "/functions/v1/whatsapp-catalog-sync", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "Authorization": "Bearer " + serviceKey,
        "apikey": serviceKey,
      },
      body: JSON.stringify({ shop_id: shopId, source: "whatsapp-command" }),
      signal: AbortSignal.timeout(50000),
    });
  } catch (error) {
    console.warn("WhatsApp catalogue sync is queued for retry:", String(error));
  }
}

async function sendShopText(phoneNumberId: string, token: string, recipient: string, body: string): Promise<void> {
  const response = await fetch(
    await graphRequestUrl(graphVersion + "/" + phoneNumberId + "/messages", token),
    {
      method: "POST",
      headers: {
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        messaging_product: "whatsapp",
        recipient_type: "individual",
        to: recipient,
        type: "text",
        text: { preview_url: false, body: body.slice(0, 3800) },
      }),
      signal: AbortSignal.timeout(20000),
    },
  );
  if (!response.ok) {
    await handleMerchantGraphFailure(phoneNumberId, response, "Merchant WhatsApp text response failed:");
    throw new Error("merchant_whatsapp_send_failed");
  }
}

async function sendShopButtons(
  phoneNumberId: string,
  token: string,
  recipient: string,
  body: string,
  buttons: Array<{ id: string; title: string }>,
): Promise<void> {
  const safeButtons = buttons.slice(0, 3).filter((button) =>
    /^[A-Za-z0-9_:-]{1,256}$/.test(button.id) && button.title.length > 0 && button.title.length <= 20
  );
  if (safeButtons.length === 0) return;
  const response = await fetch(
    await graphRequestUrl(graphVersion + "/" + phoneNumberId + "/messages", token),
    {
      method: "POST",
      headers: {
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        messaging_product: "whatsapp",
        recipient_type: "individual",
        to: recipient,
        type: "interactive",
        interactive: {
          type: "button",
          body: { text: body.slice(0, 1024) },
          action: {
            buttons: safeButtons.map((button) => ({
              type: "reply",
              reply: { id: button.id, title: button.title },
            })),
          },
        },
      }),
      signal: AbortSignal.timeout(20000),
    },
  );
  if (!response.ok) {
    await handleMerchantGraphFailure(phoneNumberId, response, "Merchant WhatsApp quick replies failed:");
    throw new Error("merchant_whatsapp_buttons_send_failed");
  }
}

async function sendShopManagerMenu(
  phoneNumberId: string,
  token: string,
  recipient: string,
  shopName: string,
  language: "sw" | "en" = "sw",
  role: "owner" | "manager" | "staff" = "owner",
): Promise<void> {
  const en = language === "en";
  const rows = en
    ? [
        { id: "KM_SUMMARY", title: "Overview", description: "Sales, orders and business status." },
        { id: "KM_PRODUCTS", title: "My products", description: "Products and categories." },
        { id: "KM_ORDERS", title: "Orders", description: "Recent orders and their status." },
        { id: "KM_STOCK", title: "Stock", description: "On-hand, reserved and available stock." },
        { id: "KM_ADD_PRODUCT", title: "Add product", description: "Add a product and its photo." },
        { id: "KM_CHANGE_PRICE", title: "Change price", description: "Update a product price securely." },
        { id: "KM_DELIVERY", title: "Delivery", description: "Delivery progress and courier activity." },
        { id: "KM_STAFF", title: "Staff", description: "Team members and permissions." },
        { id: "KM_PURCHASES", title: "Purchases", description: "Suppliers and purchase orders." },
        { id: "KM_MORE", title: "More services", description: "Reports, credit, branches and settings." },
      ]
    : [
        { id: "KM_SUMMARY", title: "Muhtasari", description: "Mauzo, oda na hali ya biashara." },
        { id: "KM_PRODUCTS", title: "Bidhaa", description: "Bidhaa na makundi ya duka." },
        { id: "KM_ORDERS", title: "Oda", description: "Oda za karibuni na hali zake." },
        { id: "KM_STOCK", title: "Stock", description: "Iliyopo, iliyohifadhiwa na inayopatikana." },
        { id: "KM_ADD_PRODUCT", title: "Ongeza bidhaa", description: "Ongeza bidhaa na picha yake." },
        { id: "KM_CHANGE_PRICE", title: "Badili bei", description: "Sasisha bei kwa uthibitisho salama." },
        { id: "KM_DELIVERY", title: "Delivery", description: "Ufuatiliaji na kazi za courier." },
        { id: "KM_STAFF", title: "Wafanyakazi", description: "Timu ya biashara na ruhusa." },
        { id: "KM_PURCHASES", title: "Manunuzi", description: "Suppliers na oda za manunuzi." },
        { id: "KM_MORE", title: "Huduma zaidi", description: "Ripoti, madeni, matawi na mipangilio." },
      ];
  const visibleRows = role === "staff"
    ? rows.filter((row) => ["KM_SUMMARY", "KM_PRODUCTS", "KM_ORDERS", "KM_STOCK"].includes(row.id))
    : rows;
  const response = await fetch(
    await graphRequestUrl(graphVersion + "/" + phoneNumberId + "/messages", token),
    {
      method: "POST",
      headers: {
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        messaging_product: "whatsapp",
        recipient_type: "individual",
        to: recipient,
        type: "interactive",
        interactive: {
          type: "list",
          header: { type: "text", text: "KHAN DIGITAL" },
          body: {
            text: en
              ? "YOUR WHSP IS YOUR STORE — Manage " + String(shopName).slice(0, 100) + " directly in WhatsApp. Choose a service below."
              : "WHSP YAKO NDIO DUKA LAKO — Simamia " + String(shopName).slice(0, 100) + " moja kwa moja ndani ya WhatsApp. Chagua huduma hapa chini.",
          },
          footer: { text: "WHSP YAKO NDIO DUKA LAKO" },
          action: {
            button: en ? "Open menu" : "Fungua menyu",
            sections: [{ title: en ? "Business services" : "Huduma za biashara", rows: visibleRows }],
          },
        },
      }),
      signal: AbortSignal.timeout(20000),
    },
  );
  if (!response.ok) {
    await handleMerchantGraphFailure(phoneNumberId, response, "Connected shop manager menu failed:");
    throw new Error("connected_shop_manager_menu_failed");
  }
}


async function sendShopManagerMoreMenu(
  phoneNumberId: string,
  token: string,
  recipient: string,
  shopName: string,
  language: "sw" | "en" = "sw",
): Promise<void> {
  const en = language === "en";
  const rows = en
    ? [
        { id: "KM_CATEGORIES", title: "Categories", description: "Organize products into categories." },
        { id: "KM_REORDER", title: "Smart reorder", description: "Review low stock and suggested purchases." },
        { id: "KM_DEBTS", title: "Customer credit", description: "Review customer credit balances." },
        { id: "KM_REPORTS", title: "Reports", description: "Sales, orders and operating reports." },
        { id: "KM_INTELLIGENCE", title: "Business intelligence", description: "Review business performance insights." },
        { id: "KM_SUPPLIERS", title: "Suppliers", description: "Supplier directory and performance." },
        { id: "KM_CLAIMS", title: "Supplier claims", description: "Track damaged, missing or disputed goods." },
        { id: "KM_TRANSFERS", title: "Stock transfers", description: "Move stock between business locations." },
        { id: "KM_CAMPAIGNS", title: "Marketing", description: "Prepare customer campaign drafts." },
        { id: "KM_PROFILE", title: "Shop profile", description: "View and update shop information." },
      ]
    : [
        { id: "KM_CATEGORIES", title: "Makundi", description: "Panga bidhaa kwenye makundi." },
        { id: "KM_REORDER", title: "Agiza tena", description: "Angalia stock ndogo na mapendekezo ya manunuzi." },
        { id: "KM_DEBTS", title: "Madeni ya wateja", description: "Angalia salio la mkopo wa wateja." },
        { id: "KM_REPORTS", title: "Ripoti", description: "Ripoti za mauzo, oda na shughuli." },
        { id: "KM_INTELLIGENCE", title: "Akili ya biashara", description: "Tathmini mwenendo na utendaji wa biashara." },
        { id: "KM_SUPPLIERS", title: "Suppliers", description: "Orodha na utendaji wa wasambazaji." },
        { id: "KM_CLAIMS", title: "Madai ya supplier", description: "Bidhaa zilizoharibika, kupotea au kugombaniwa." },
        { id: "KM_TRANSFERS", title: "Uhamisho wa stock", description: "Hamisha stock kati ya maeneo ya biashara." },
        { id: "KM_CAMPAIGNS", title: "Masoko", description: "Andaa rasimu za kampeni kwa wateja." },
        { id: "KM_PROFILE", title: "Taarifa za duka", description: "Angalia na badili taarifa za duka." },
      ];
  const response = await fetch(
    await graphRequestUrl(graphVersion + "/" + phoneNumberId + "/messages", token),
    {
      method: "POST",
      headers: { "Authorization": "Bearer " + token, "Content-Type": "application/json" },
      body: JSON.stringify({
        messaging_product: "whatsapp",
        recipient_type: "individual",
        to: recipient,
        type: "interactive",
        interactive: {
          type: "list",
          body: {
            text: en
              ? "More services for " + String(shopName).slice(0, 100) + ". Choose a service below. Send MENU to return to the main menu."
              : "Huduma zaidi za " + String(shopName).slice(0, 100) + ". Chagua huduma hapa chini. Tuma MENYU kurudi kwenye menyu kuu.",
          },
          action: {
            button: en ? "More services" : "Huduma zaidi",
            sections: [{ title: en ? "Business tools" : "Zana za biashara", rows }],
          },
        },
      }),
      signal: AbortSignal.timeout(20000),
    },
  );
  if (!response.ok) {
    await handleMerchantGraphFailure(phoneNumberId, response, "Connected shop manager more menu failed:");
    throw new Error("connected_shop_manager_more_menu_failed");
  }
}

async function sendShopLocationRequest(
  phoneNumberId: string,
  token: string,
  recipient: string,
  shopName: string,
  language: "sw" | "en" = "sw",
): Promise<void> {
  const response = await fetch(
    await graphRequestUrl(graphVersion + "/" + phoneNumberId + "/messages", token),
    {
      method: "POST",
      headers: {
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        messaging_product: "whatsapp",
        recipient_type: "individual",
        to: recipient,
        type: "interactive",
        interactive: {
          type: "location_request_message",
          body: {
            type: "text",
            text: language === "en"
              ? "Thank you for ordering from " + shopName + ". Tap the button below to share your delivery location. Your location will be used to coordinate this order."
              : "Asante kwa kuagiza " + shopName + ". Gusa kitufe hapa chini utume eneo la kupokea bidhaa. Eneo lako litatumika kuratibu delivery ya oda hii.",
          },
          action: { name: "send_location" },
        },
      }),
      signal: AbortSignal.timeout(20000),
    },
  );
  if (!response.ok) {
    await handleMerchantGraphFailure(phoneNumberId, response, "WhatsApp delivery location request failed:");
    throw new Error("merchant_whatsapp_location_request_failed");
  }
}

async function sendShopCustomerMenu(
  phoneNumberId: string,
  token: string,
  recipient: string,
  shopName: string,
  language: "sw" | "en" = "sw",
): Promise<void> {
  const en = language === "en";
  const response = await fetch(
    await graphRequestUrl(graphVersion + "/" + phoneNumberId + "/messages", token),
    {
      method: "POST",
      headers: {
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        messaging_product: "whatsapp",
        recipient_type: "individual",
        to: recipient,
        type: "interactive",
        interactive: {
          type: "list",
          body: {
            text: (en ? "Welcome to " : "Karibu ") + shopName + (en ? "! This is your customer service dashboard. Choose a service to use here on WhatsApp." : "! Hii ndiyo dashibodi yako ya huduma za mteja. Chagua huduma unayotaka kutumia hapa WhatsApp.")
          },
          action: {
            button: en ? "Open services" : "Fungua huduma",
            sections: [{
              title: en ? "Customer services" : "Huduma za mteja",
              rows: [
                { id: "KHAN_CATALOG", title: en ? "Shop products" : "Nunua bidhaa", description: en ? "Browse products, photos and prices." : "Tazama bidhaa, picha na bei za duka." },
                { id: "KHAN_TRACK_ORDERS", title: en ? "Track orders" : "Fuatilia oda", description: en ? "Check order and delivery status." : "Angalia hali ya oda na delivery zako." },
                { id: "KHAN_MY_CREDIT", title: en ? "My account / credit" : "Akaunti / deni", description: en ? "View your balance and account history." : "Angalia salio na historia ya akaunti yako." },
                { id: "POINTI", title: en ? "My points" : "Pointi zangu", description: en ? "View points earned at this shop." : "Angalia pointi ulizokusanya kwenye duka." },
                { id: "TAARIFA ZANGU", title: en ? "Order updates" : "Taarifa za oda", description: en ? "Manage order update notifications." : "Angalia kama taarifa za oda zimewashwa." },
                { id: "KHAN_SHOP_HELP", title: en ? "Shop help" : "Msaada wa duka", description: en ? "Get service instructions and support." : "Pata maelekezo na msaada wa huduma." },
                { id: "KHAN_LANGUAGE", title: en ? "Language" : "Lugha", description: en ? "Choose English or Kiswahili." : "Chagua English au Kiswahili." }
              ]
            }]
          }
        }
      }),
      signal: AbortSignal.timeout(20000),
    },
  );
  if (!response.ok) {
    await handleMerchantGraphFailure(phoneNumberId, response, "WhatsApp customer dashboard menu failed:");
    throw new Error("merchant_whatsapp_customer_menu_send_failed");
  }
}

async function sendShopUnavailableMenu(
  phoneNumberId: string,
  token: string,
  recipient: string,
  shopName: string,
  language: "sw" | "en" = "sw",
): Promise<void> {
  await sendShopText(
    phoneNumberId,
    token,
    recipient,
    language === "en"
       ? "Welcome to " + shopName + "! This shop has not connected its WhatsApp product catalogue yet. The seller must finish catalogue setup before you can shop here without leaving WhatsApp. Please try again later or contact the shop."
       : "Karibu " + shopName + "! Kwa sasa duka halijaunganisha katalogi ya bidhaa kwenye WhatsApp. Ili ununue bila kutoka WhatsApp, muuzaji anahitaji kukamilisha muunganisho wa katalogi. Tafadhali jaribu tena baadaye au omba msaada."
  );
  await sendShopButtons(phoneNumberId, token, recipient,
    language === "en" ? "What would you like to do?" : "Ungependa kufanya nini?", [
    { id: "KHAN_CATALOG_RETRY", title: language === "en" ? "Try again" : "Jaribu tena" },
    { id: "KHAN_SHOP_HELP", title: language === "en" ? "Get help" : "Pata msaada" },
  ]);
}

async function sendShopCatalog(
  phoneNumberId: string,
  token: string,
  recipient: string,
  shopId: string,
  catalogId: string,
  shopName: string,
  language: "sw" | "en" = "sw",
): Promise<void> {
  // Prefer a native WhatsApp multi-product message so customers can see
  // product photos, prices and add items to their WhatsApp cart in-chat.
  // Retailer IDs are scoped to this exact shop and Meta catalog.
  const [baseMapping, variantMapping] = await Promise.all([
    admin.schema("private").from("whatsapp_catalog_items")
      .select("product_id,retailer_id")
      .eq("shop_id", shopId).eq("catalog_id", catalogId).limit(100),
    admin.schema("private").from("whatsapp_catalog_variant_items")
      .select("product_id,variant_id,retailer_id")
      .eq("shop_id", shopId).eq("catalog_id", catalogId).limit(100),
  ]);
  const activeVariantParents = new Set((variantMapping.data || []).map((row: any) => String(row.product_id)));
  const baseRetailerIds = (baseMapping.data || [])
    .filter((row: any) => !activeVariantParents.has(String(row.product_id)))
    .map((row: any) => String(row.retailer_id || ""));
  const variantRetailerIds = (variantMapping.data || []).map((row: any) => String(row.retailer_id || ""));
  const retailerIds = [...baseRetailerIds, ...variantRetailerIds]
    .filter((id: string) => /^[0-9a-f-]{36}$/i.test(id))
    .slice(0, 30);
  const mappingError = baseMapping.error || variantMapping.error;

  if (!mappingError && retailerIds.length > 0) {
    const productListResponse = await fetch(
      await graphRequestUrl(graphVersion + "/" + phoneNumberId + "/messages", token),
      {
        method: "POST",
        headers: {
          "Authorization": "Bearer " + token,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          messaging_product: "whatsapp",
          recipient_type: "individual",
          to: recipient,
          type: "interactive",
          interactive: {
            type: "product_list",
            header: { type: "text", text: shopName.slice(0, 60) },
            body: {
              text: language === "en"
                ? "Browse our available products, view photos and prices, then add what you need to your WhatsApp cart."
                : "Angalia bidhaa zetu, picha na bei. Chagua unazohitaji na uziongeze kwenye kikapu chako cha WhatsApp.",
            },
            footer: { text: "Khan Digital" },
            action: {
              catalog_id: catalogId,
              sections: [{
                title: language === "en" ? "Our products" : "Bidhaa zetu",
                product_items: retailerIds.map((product_retailer_id: string) => ({ product_retailer_id })),
              }],
            },
          },
        }),
        signal: AbortSignal.timeout(20000),
      },
    );

    if (productListResponse.ok) return;
    const detail = await productListResponse.text().catch(() => "");
    console.warn("WhatsApp multi-product message failed; falling back to catalog message:",
      productListResponse.status, detail.slice(0, 400));
  } else if (mappingError) {
    console.warn("WhatsApp catalogue item lookup failed; using catalog message fallback:",
      mappingError.message);
  }

  // Safe fallback: opens the complete connected Meta catalogue in WhatsApp.
  const response = await fetch(
    await graphRequestUrl(graphVersion + "/" + phoneNumberId + "/messages", token),
    {
      method: "POST",
      headers: {
        "Authorization": "Bearer " + token,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        messaging_product: "whatsapp",
        recipient_type: "individual",
        to: recipient,
        type: "interactive",
        interactive: {
          type: "catalog_message",
          body: {
            text: language === "en"
              ? "Welcome to " + shopName + "! Tap below to browse product photos and prices in the WhatsApp catalogue."
              : "Karibu " + shopName + "! Gusa hapa kuona picha, bidhaa na bei kwenye katalogi ya WhatsApp.",
          },
          action: { name: "catalog_message" },
        },
      }),
      signal: AbortSignal.timeout(20000),
    },
  );
  if (!response.ok) {
    await handleMerchantGraphFailure(phoneNumberId, response, "Merchant WhatsApp catalogue response failed:");
    throw new Error("merchant_whatsapp_catalog_send_failed");
  }
}

async function deterministicUuid(value: string): Promise<string> {
  const bytes = new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode("khan-whatsapp-order:" + value))).slice(0,16);
  bytes[6] = (bytes[6] & 0x0f) | 0x50;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hexValue = hex(bytes);
  return hexValue.slice(0,8) + "-" + hexValue.slice(8,12) + "-" + hexValue.slice(12,16) + "-" +
    hexValue.slice(16,20) + "-" + hexValue.slice(20);
}

async function createOrderFromWhatsApp(
  message: any,
  value: any,
  connection: any,
  language: "sw" | "en" = "sw",
): Promise<{ text: string; orderId?: string; orderReference?: string }> {
  const rawItems = message.order?.product_items;
  if (!Array.isArray(rawItems) || rawItems.length < 1 || rawItems.length > 100) {
    return { text: language === "en" ? "Your cart contains unreadable items. Please reopen the catalogue and try again." : "Oda haikuwa na bidhaa zinazosomeka. Tafadhali fungua katalogi tena kisha jaribu kuagiza." };
  }

  const quantities = new Map<string, number>();
  for (const item of rawItems) {
    const retailerId = String(item.product_retailer_id || "");
    const quantity = Number(item.quantity);
    if (!/^[0-9a-f-]{36}$/i.test(retailerId) || !Number.isSafeInteger(quantity) || quantity < 1 || quantity > 10000) {
      return { text: language === "en" ? "Some products or quantities are invalid. Please reopen the shop catalogue." : "Baadhi ya bidhaa au idadi ya oda si sahihi. Fungua katalogi ya duka tena." };
    }
    quantities.set(retailerId, (quantities.get(retailerId) || 0) + quantity);
  }
  if (Array.from(quantities.values()).some((quantity) => quantity > 10000)) {
    return { text: language === "en" ? "The quantity of an item exceeds the allowed limit." : "Idadi ya bidhaa kwenye oda imezidi kiwango kinachoruhusiwa." };
  }

  const retailerIds = Array.from(quantities.keys());
  const [baseItems, variantItems] = await Promise.all([
    admin.schema("private").from("whatsapp_catalog_items")
      .select("product_id,retailer_id")
      .eq("shop_id", connection.shop_id)
      .eq("catalog_id", connection.catalog_id)
      .in("retailer_id", retailerIds),
    admin.schema("private").from("whatsapp_catalog_variant_items")
      .select("product_id,variant_id,retailer_id")
      .eq("shop_id", connection.shop_id)
      .eq("catalog_id", connection.catalog_id)
      .in("retailer_id", retailerIds),
  ]);
  if (baseItems.error || variantItems.error) {
    console.error("WhatsApp cart catalogue mapping lookup failed:", baseItems.error?.message || variantItems.error?.message);
    throw new Error("whatsapp_cart_catalog_mapping_failed");
  }
  const itemByRetailer = new Map<string, { product_id: string; variant_id?: string }>();
  for (const row of baseItems.data || []) itemByRetailer.set(String(row.retailer_id), { product_id: String(row.product_id) });
  for (const row of variantItems.data || []) itemByRetailer.set(String(row.retailer_id), { product_id: String(row.product_id), variant_id: String(row.variant_id) });
  if (itemByRetailer.size !== retailerIds.length) {
    return { text: language === "en" ? "One or more selected items are no longer in this shop catalogue. Please reopen the catalogue." : "Bidhaa moja au zaidi ulizochagua hazipo tena kwenye katalogi ya duka hili. Tafadhali fungua katalogi tena." };
  }
  const items = retailerIds.map((retailerId) => ({
    ...itemByRetailer.get(retailerId)!,
    quantity: quantities.get(retailerId)!,
  }));

  const sender = String(message.from || "");
  if (!/^[0-9]{8,15}$/.test(sender)) {
    return { text: language === "en" ? "The customer's WhatsApp number could not be verified." : "Namba ya WhatsApp ya mteja haikuweza kuthibitishwa." };
  }
  const contact = (value.contacts || []).find((item: any) => String(item.wa_id || "") === sender);
  const profileName = String(contact?.profile?.name || "WhatsApp Customer").trim().slice(0,100);
  const requestId = await deterministicUuid(String(message.id));

  const { data, error } = await admin.rpc("create_public_order", {
    p_shop_id: connection.shop_id,
    p_customer_name: profileName.length >= 2 ? profileName : "WhatsApp Customer",
    p_customer_phone: sender,
    p_delivery_note: "Oda imetumwa kupitia WhatsApp.",
    p_items: items,
    p_request_id: requestId,
  });
  if (error) {
    const detail = error.message || "";
    if (detail.includes("One or more products are unavailable")) {
      return { text: language === "en" ? "Sorry, one or more products are currently unavailable. Please review the catalogue and place a new order." : "Samahani, bidhaa moja au zaidi hazipatikani kwa sasa. Tafadhali tuma oda mpya baada ya kuangalia katalogi." };
    }
    if (detail.includes("Invalid product or quantity") || detail.includes("Invalid order items")) {
      return { text: language === "en" ? "The order contains an invalid product or quantity. Please try again from the catalogue." : "Oda ina bidhaa au idadi isiyo sahihi. Tafadhali jaribu tena kupitia katalogi." };
    }
    console.error("WhatsApp order save failed:", detail);
    throw new Error("whatsapp_order_save_failed");
  }

  const order = Array.isArray(data) ? data[0] : data;
  if (!order?.order_reference || !order?.order_id) throw new Error("whatsapp_order_reference_missing");
  return {
    orderId: String(order.order_id),
    orderReference: String(order.order_reference),
    text: [
      (language === "en" ? "We received your order at " : "Tumepokea oda yako kwa ") + connection.shop_name + ".",
      (language === "en" ? "Order number: " : "Namba ya oda: ") + order.order_reference,
      (language === "en" ? "Total: " : "Jumla: ") + money(order.total_amount, order.currency),
      language === "en" ? "Next: share your delivery location using the WhatsApp button I will send." : "Hatua inayofuata: tuma eneo la kupokea bidhaa kupitia kitufe cha WhatsApp nitakachokutumia.",
      language === "en" ? "The seller will confirm availability and the delivery cost or arrangement." : "Muuzaji atathibitisha upatikanaji na gharama/utaratibu wa delivery.",
    ].join("\n"),
  };
}

async function processShopCustomerMessage(message: any, value: any, phoneNumberId: string, senderHash: string): Promise<void> {
  const connectionResult = await admin.rpc("whatsapp_get_meta_webhook_connection", {
    p_phone_number_id: phoneNumberId,
  });
  if (connectionResult.error) throw new Error("merchant_connection_lookup_failed");
  const connection = connectionResult.data;
  if (!connection?.shop_id || !connection?.token) return;

  const languageResult = await admin.schema("private").rpc("whatsapp_get_customer_language", {
    p_phone_number_id: phoneNumberId,
    p_sender_hash: senderHash,
  });
  if (languageResult.error) throw new Error("customer_language_lookup_failed");
  let customerLanguage: "sw" | "en" = languageResult.data === "en" ? "en" : "sw";

  const incomingText = message.type === "text" ? cleanText(String(message.text?.body || "")) : "";
  const interactiveReplyId = message.type === "interactive"
    ? String(message.interactive?.list_reply?.id || message.interactive?.button_reply?.id || "")
    : message.type === "button"
    ? String(message.button?.payload || "")
    : "";

  // A verified shop owner/manager/staff member may operate this same shop
  // through its own connected WhatsApp Business number. Customer messages
  // remain on the customer path unless the sender is explicitly linked to
  // this exact shop; this prevents cross-tenant command execution.
  const managerContextResult = await admin.rpc("whatsapp_manager_context", {
    p_sender_hash: senderHash,
  });
  if (managerContextResult.error) throw new Error("whatsapp_connected_number_manager_lookup_failed");
  const managerRows = Array.isArray(managerContextResult.data)
    ? managerContextResult.data
    : (managerContextResult.data ? [managerContextResult.data] : []);
  const connectedNumberManager = managerRows[0];
  const managerRoleValue = String(connectedNumberManager?.operator_role || "").toLowerCase();
  const managerRole: "owner" | "manager" | "staff" =
    managerRoleValue === "owner" || managerRoleValue === "manager" || managerRoleValue === "staff"
      ? managerRoleValue
      : "staff";

  if (connectedNumberManager?.shop_id &&
      String(connectedNumberManager.shop_id) === String(connection.shop_id)) {
    const managerLanguageResult = await admin.schema("private").rpc("whatsapp_get_manager_language", {
      p_phone_number_id: phoneNumberId,
      p_sender_hash: senderHash,
    });
    if (managerLanguageResult.error) throw new Error("connected_number_manager_language_lookup_failed");
    const managerLanguage: "sw" | "en" = managerLanguageResult.data === "en" ? "en" : "sw";
    const selectedId = message.type === "interactive"
      ? String(message.interactive?.list_reply?.id || message.interactive?.button_reply?.id || "")
      : message.type === "button"
      ? String(message.button?.payload || "")
      : "";

    const connectedManagerCommands: Record<string, string> = {
      KM_SUMMARY: "MUHTASARI",
      KM_ORDERS: "ODA",
      KM_STOCK: "STOCK",
      KM_DELIVERY: "DELIVERY RIPOTI",
      KM_STAFF: "WAFANYAKAZI",
      KM_PURCHASES: "MANUNUZI",
      KM_CATEGORIES: "MAKUNDI",
      KM_REORDER: "REORDER",
      KM_DEBTS: "DENI",
      KM_REPORTS: "RIPOTI",
      KM_INTELLIGENCE: "INTEL",
      KM_SUPPLIERS: "SUPPLIERS",
      KM_CLAIMS: "CLAIMS",
      KM_TRANSFERS: "OMBI UGAVI",
      KM_CAMPAIGNS: "KAMPENI",
      KM_PROFILE: "DUKA",
    };
    const connectedManagerPrompts: Record<string, string> = {
      KM_PRODUCTS: managerLanguage === "en"
        ? "PRODUCTS & VARIANTS\nList products: BIDHAA\nList variants: VARIANT ORODHA Product name\nAdd variant: VARIANT ONGEZA Product | Variant | size=Large,color=Blue | SKU | Price\nEdit variant: VARIANT BADILI Product | Old variant | New variant | size=Large,color=Blue | SKU | Price\nDisable: VARIANT ZIMA Product | Variant\nEnable: VARIANT WASHA Product | Variant\nExample: VARIANT ONGEZA T-Shirt | Blue / Large | size=Large,color=Blue | TS-BL | 25000\nOnly the shop owner or manager can add, edit or activate variants."
        : "BIDHAA NA VARIANTS\nOrodha ya bidhaa: BIDHAA\nOrodha ya variants: VARIANT ORODHA Jina la bidhaa\nOngeza variant: VARIANT ONGEZA Bidhaa | Variant | size=Large,color=Blue | SKU | Bei\nBadili variant: VARIANT BADILI Bidhaa | Jina la zamani | Jina jipya | size=Large,color=Blue | SKU | Bei\nZima: VARIANT ZIMA Bidhaa | Variant\nWasha: VARIANT WASHA Bidhaa | Variant\nMfano: VARIANT ONGEZA T-Shirt | Blue / Large | size=Large,color=Blue | TS-BL | 25000\nMmiliki au meneja pekee ndiye anayeweza kuongeza, kubadili au kuwasha variants.",
      KM_ADD_PRODUCT: managerLanguage === "en"
        ? "Add a product: ONGEZA Product name | Price\nExample: ONGEZA Sugar 1kg | 3000\nAfter confirmation, send the product photo here."
        : "Ongeza bidhaa: ONGEZA Jina la bidhaa | Bei\nMfano: ONGEZA Sukari 1kg | 3000\nBaada ya kuthibitisha, tuma picha ya bidhaa hapa.",
      KM_CHANGE_PRICE: managerLanguage === "en"
        ? "Change price: BEI Product name | New price\nExample: BEI Sugar 1kg | 3500"
        : "Badili bei: BEI Jina la bidhaa | Bei mpya\nMfano: BEI Sukari 1kg | 3500",
    };

    if (managerRole === "staff") {
      connectedManagerPrompts.KM_PRODUCTS = managerLanguage === "en"
        ? "PRODUCTS\nList products: BIDHAA\nView stock: STOCK"
        : "BIDHAA\nOrodha ya bidhaa: BIDHAA\nKuangalia stock: STOCK";
    }

    if (message.type === "text" && /^(LUGHA|LANGUAGE)$/i.test(incomingText)) {
      await sendShopButtons(
        phoneNumberId,
        connection.token,
        String(message.from),
        managerLanguage === "en" ? "Choose your manager language." : "Chagua lugha ya usimamizi.",
        [
          { id: "KM_LANG_SW", title: "Kiswahili" },
          { id: "KM_LANG_EN", title: "English" },
        ],
      );
    } else if (/^(KM_LANG_EN|KM_LANG_SW)$/i.test(selectedId || incomingText)) {
      const nextLanguage: "sw" | "en" = (selectedId || incomingText) === "KM_LANG_EN" ? "en" : "sw";
      const savedLanguage = await admin.schema("private").rpc("whatsapp_set_manager_language", {
        p_phone_number_id: phoneNumberId,
        p_sender_hash: senderHash,
        p_language: nextLanguage,
      });
      if (savedLanguage.error || savedLanguage.data !== true) throw new Error("connected_manager_language_save_failed");
      managerLanguage = nextLanguage;
      await sendShopText(
        phoneNumberId,
        connection.token,
        String(message.from),
        managerLanguage === "en"
          ? "Your manager language is now English. Send MENU to open your business services."
          : "Lugha ya usimamizi sasa ni Kiswahili. Tuma MENYU kuona huduma za biashara.",
      );
    } else if (message.type === "text" && /^(MENYU|MENU|MSAADA|HELP)$/i.test(incomingText)) {
      await sendShopManagerMenu(phoneNumberId, connection.token, String(message.from), connection.shop_name, managerLanguage, managerRole);
    } else if (selectedId === "KM_MORE") {
      if (managerRole === "staff") {
        await sendShopText(phoneNumberId, connection.token, String(message.from),
          managerLanguage === "en"
            ? "More business services are available to the shop owner or manager. Contact them if you need access."
            : "Huduma nyingine za biashara zinapatikana kwa mmiliki au meneja. Wasiliana nao ikiwa unahitaji ruhusa.");
      } else {
        await sendShopManagerMoreMenu(phoneNumberId, connection.token, String(message.from), connection.shop_name, managerLanguage);
      }
    } else if (message.type === "image") {
      await sendShopText(
        phoneNumberId,
        connection.token,
        String(message.from),
        await handleAssistantProductImage(senderHash, message, connection.token),
      );
    } else if (connectedManagerPrompts[selectedId]) {
      await sendShopText(phoneNumberId, connection.token, String(message.from), connectedManagerPrompts[selectedId]);
    } else {
      // Keep the merchant's own WhatsApp number fully usable in either
      // supported language. The command engine uses canonical Swahili
      // commands internally; normalize English aliases before dispatch.
      let command = connectedManagerCommands[selectedId] || incomingText;
      const englishAliases: Record<string, string> = {
        SUMMARY: "MUHTASARI",
        OVERVIEW: "MUHTASARI",
        REPORT: "RIPOTI",
        PRODUCTS: "BIDHAA",
        ORDERS: "ODA",
        PURCHASES: "MANUNUZI",
        "PURCHASE ORDERS": "MANUNUZI",
        STAFF: "WAFANYAKAZI",
        TEAM: "WAFANYAKAZI",
        "DELIVERY REPORT": "DELIVERY RIPOTI",
        CATEGORIES: "MAKUNDI",
        "SMART REORDER": "REORDER",
        "CUSTOMER CREDIT": "DENI",
        DEBTS: "DENI",
        REPORTS: "RIPOTI",
        INTELLIGENCE: "INTEL",
        "BUSINESS INTELLIGENCE": "INTEL",
        COSTS: "GHARAMA",
        PROFIT: "GHARAMA",
        "STOCK VALUE": "GHARAMA",
        CAMPAIGNS: "KAMPENI",
        "SHOP PROFILE": "DUKA",
        TRANSFERS: "OMBI UGAVI",
        MESSAGES: "UJUMBE",
        MENU: "MENYU",
        HELP: "MENYU",
      };
      const normalized = command.trim().toUpperCase();
      command = englishAliases[normalized] || command;
      const commandPrefixes: Array<[RegExp, string]> = [
                [/^OPEN\s+VARIANT\s+CLAIM\s+/i, "CLAIM FUNGUA VARIANT "],
        [/^ADD\s+VARIANT\s+TO\s+PO\s+/i, "PO ONGEZA VARIANT "],
        [/^CREATE\s+VARIANT\s+PO\s+/i, "PO ANZA VARIANT "],
        [/^RECEIVE\s+VARIANT\s+PO\s+/i, "PO POKEA VARIANT KAGUZI "],
[/^ADD\s+VARIANT\s+/i, "VARIANT ONGEZA "],
        [/^EDIT\s+VARIANT\s+/i, "VARIANT BADILI "],
        [/^DISABLE\s+VARIANT\s+/i, "VARIANT ZIMA "],
        [/^ENABLE\s+VARIANT\s+/i, "VARIANT WASHA "],
        [/^LIST\s+VARIANTS\s+/i, "VARIANT ORODHA "],
        [/^START\s+VARIANT\s+TRANSFER\s+/i, "UGAVI ANZA VARIANT "],
        [/^DISPATCH\s+VARIANT\s+TRANSFER\s+/i, "UGAVI TUMA VARIANT "],
        [/^RECEIVE\s+VARIANT\s+TRANSFER\s+/i, "UGAVI POKEA VARIANT "],
        [/^ADD\s+PRODUCT\s+/i, "ONGEZA "],
        [/^(?:CHANGE\\s+PRICE|PRICE)\\s+/i, "BEI "],
        [/^CONFIRM\\s+ORDER\\s+/i, "THIBITISHA ODA "],
        [/^COMPLETE\\s+ORDER\\s+/i, "KAMILISHA ODA "],
        [/^CANCEL\\s+ORDER\\s+/i, "GHAIRI ODA "],
        [/^SET\\s+STOCK\\s+/i, "WEKA STOCK "],
        [/^ADD\\s+STOCK\\s+/i, "ONGEZA STOCK "],
        [/^REDUCE\\s+STOCK\\s+/i, "PUNGUZA STOCK "],
        [/^SET\s+VARIANT\s+STOCK\s+/i, "WEKA VARIANT STOCK "],
        [/^ADD\s+VARIANT\s+STOCK\s+/i, "ONGEZA VARIANT STOCK "],
        [/^REDUCE\s+VARIANT\s+STOCK\s+/i, "PUNGUZA VARIANT STOCK "],
        [/^LIST\\s+STAFF$/i, "WAFANYAKAZI"],
      ];
      for (const [pattern, prefix] of commandPrefixes) {
        if (pattern.test(command)) {
          command = command.replace(pattern, prefix);
          break;
        }
      }
      const answer = command
        ? await handleCommand(senderHash, command, String(message.id || ""), sender)
        : (managerLanguage === "en"
          ? "Send MENU to see your shop services, or type a command such as SUMMARY, PRODUCTS, ORDERS or STOCK."
          : "Tuma MENYU kuona huduma za duka lako, au andika amri kama MUHTASARI, BIDHAA, ODA au STOCK.");
      await sendShopText(
        phoneNumberId,
        connection.token,
        String(message.from),
        localizeManagerResponse(answer, managerLanguage),
      );
    }
    return;
  }

  if (/^(POINTI|POINTI ZANGU|LOYALTY|MY POINTS)$/i.test(incomingText)) {
    const customerPhone = String(message.from || "").replace(/\D/g, "");
    if (!/^[0-9]{8,15}$/.test(customerPhone) || !senderHashSecret) {
      await sendShopText(phoneNumberId, connection.token, String(message.from),
        customerLanguage === "en" ? "I could not verify your WhatsApp number. Please try again." : "Sijaweza kuthibitisha namba yako ya WhatsApp. Tafadhali jaribu tena.");
      return;
    }
    const customerPhoneHash = await hmac(senderHashSecret, "customer-credit:" + customerPhone);
    const loyalty = await admin.rpc("whatsapp_loyalty_customer_statement", {
      p_shop_id: connection.shop_id,
      p_customer_phone: customerPhone,
      p_customer_phone_hash: customerPhoneHash,
    });
    if (loyalty.error) {
      console.error("WhatsApp loyalty statement failed:", loyalty.error.message);
      await sendShopText(phoneNumberId, connection.token, String(message.from),
        customerLanguage === "en" ? "Sorry, we cannot retrieve your points right now. Please try again later." : "Samahani, hatujaweza kupata pointi zako kwa sasa. Jaribu tena baadaye.");
      return;
    }
    const statement = loyalty.data || {};
    const balances = Array.isArray(statement.balances) ? statement.balances : [];
    const history = Array.isArray(statement.history) ? statement.history : [];
    const balanceLines = balances.length
      ? balances.map((item: any) => String(item.points) + (customerLanguage === "en" ? " points · " : " pointi · ") + String(item.currency))
      : [customerLanguage === "en" ? "You have no points yet. Earn points on completed orders." : "Bado huna pointi. Pata pointi baada ya oda yako kukamilika."];
    const historyLines = history.slice(0, 5).map((item: any) =>
      (Number(item.points) > 0 ? "+" : "") + String(item.points) + (customerLanguage === "en" ? " points · " : " pointi · ") +
      String(item.note || item.entry_type) + " (" + String(item.currency) + ")"
    );
    await sendShopText(phoneNumberId, connection.token, String(message.from), [
      (customerLanguage === "en" ? "YOUR POINTS · " : "POINTI ZAKO · ") + String(connection.shop_name),
      ...balanceLines,
      "",
      customerLanguage === "en" ? "RECENT ACTIVITY" : "MIAMALA YA KARIBUNI",
      ...(historyLines.length ? historyLines : [customerLanguage === "en" ? "No transactions yet." : "Hakuna miamala bado."]),
      "",
      customerLanguage === "en" ? "Points are awarded for completed orders. Balances in different currencies are tracked separately." : "Pointi hutolewa kwa oda zilizokamilishwa. Pointi za sarafu tofauti huhesabiwa tofauti.",
      customerLanguage === "en" ? "Redeeming points or rewards is not available yet." : "Kwa sasa matumizi ya pointi/zawadi bado hayajafunguliwa.",
    ].join("\n"));
    return;
  }

  if (/^(ANZA MATANGAZO|JIUNGE MATANGAZO|OFa MATANGAZO|START ADS|SUBSCRIBE ADS)$/i.test(incomingText)) {
    const result = await admin.rpc("whatsapp_set_marketing_consent", {
      p_shop_id: connection.shop_id, p_sender_hash: senderHash, p_enabled: true,
    });
    if (result.error) throw new Error("marketing_consent_opt_in_failed");
    await sendShopText(phoneNumberId, connection.token, String(message.from),
      customerLanguage === "en" ? "You are subscribed to promotions from " + String(connection.shop_name) + ". You can unsubscribe any time by sending STOP ADS." : "Umejiunga kupokea matangazo ya " + String(connection.shop_name) + ". Unaweza kujiondoa muda wowote kwa kutuma ACHA MATANGAZO.");
    return;
  }

  if (/^(ACHA MATANGAZO|STOP ADS|UNSUBSCRIBE)$/i.test(incomingText)) {
    const result = await admin.rpc("whatsapp_set_marketing_consent", {
      p_shop_id: connection.shop_id, p_sender_hash: senderHash, p_enabled: false,
    });
    if (result.error) throw new Error("marketing_consent_opt_out_failed");
    await sendShopText(phoneNumberId, connection.token, String(message.from),
      customerLanguage === "en" ? "You have unsubscribed from promotions by " + String(connection.shop_name) + ". You will not receive new marketing messages from this shop." : "Umejiondoa kwenye matangazo ya " + String(connection.shop_name) + ". Hutapokea matangazo mapya kutoka duka hili.");
    return;
  }

  if (/^(STOP|ACHA|ZIMA TAARIFA|SIMAMISHA TAARIFA)$/i.test(incomingText)) {
    const preference = await admin.rpc("whatsapp_set_customer_order_notifications", {
      p_shop_id: connection.shop_id, p_sender_hash: senderHash, p_enabled: false,
    });
    if (preference.error) throw new Error("customer_notification_opt_out_failed");

    // A general STOP is a global opt-out for this shop: disable both service
    // notifications and marketing consent. Rejoining marketing stays explicit.
    const marketing = await admin.rpc("whatsapp_set_marketing_consent", {
      p_shop_id: connection.shop_id, p_sender_hash: senderHash, p_enabled: false,
    });
    if (marketing.error) throw new Error("marketing_consent_opt_out_failed");

    await sendShopText(phoneNumberId, connection.token, String(message.from),
      customerLanguage === "en" ? "Done. Order updates and marketing messages from this shop are off. You can still place and track orders. Send START to re-enable order updates, or START ADS to opt in to promotions." : "Sawa. Umezima taarifa za oda na matangazo ya duka hili. Bado unaweza kuagiza na kufuatilia oda zako. Tuma ANZA kwa taarifa za oda, au ANZA MATANGAZO ukiamua kujiunga tena na matangazo.");
    return;
  }

  if (/^(ANZA|START|WASHA TAARIFA|ENABLE UPDATES|ORDER UPDATES ON)$/i.test(incomingText)) {
    const preference = await admin.rpc("whatsapp_set_customer_order_notifications", {
      p_shop_id: connection.shop_id, p_sender_hash: senderHash, p_enabled: true,
    });
    if (preference.error) throw new Error("customer_notification_opt_in_failed");
    await sendShopText(phoneNumberId, connection.token, String(message.from),
      customerLanguage === "en" ? "You are subscribed to order updates from this shop. Send STOP any time to turn them off. Messages are sent only when permitted by WhatsApp and Meta." : "Umejiunga kupokea taarifa za mabadiliko ya oda za duka hili. Unaweza kuzizima muda wowote kwa kutuma STOP. Taarifa zitatumwa tu pale WhatsApp na Meta zinaruhusu.");
    return;
  }

  if (/^(TAARIFA|TAARIFA ZANGU|MY NOTIFICATIONS|UPDATE STATUS)$/i.test(incomingText)) {
    const preference = await admin.rpc("whatsapp_get_customer_order_notification_preferences", {
      p_shop_id: connection.shop_id, p_sender_hash: senderHash,
    });
    if (preference.error) throw new Error("customer_notification_preference_lookup_failed");
    const enabled = preference.data?.order_updates_enabled === true;
    await sendShopText(phoneNumberId, connection.token, String(message.from),
      enabled
        ? (customerLanguage === "en" ? "Order updates: ON. Send STOP to turn them off." : customerLanguage === "en" ? "Order updates: ON. Send STOP to turn them off." : "Taarifa za oda: ZIMEWASHWA. Tuma STOP kuzizima.")
        : (customerLanguage === "en" ? "Order updates: OFF. Send START to subscribe to order updates." : customerLanguage === "en" ? "Order updates: OFF. Send START to subscribe to order updates." : "Taarifa za oda: ZIMEZIMWA. Tuma ANZA kujiunga kupokea taarifa za mabadiliko ya oda."));
    return;
  }

  const courierProfileResult = await admin.rpc("whatsapp_courier_get_profile", { p_sender_hash: senderHash });
  if (courierProfileResult.error) throw new Error("whatsapp_courier_profile_lookup_failed");
  const courierProfile = courierProfileResult.data;

  if (!courierProfile && /^COURIER\s+JIUNGE\s*\|/i.test(incomingText)) {
    const join = incomingText.match(/^COURIER\s+JIUNGE\s*\|\s*(.{2,100}?)\s*\|\s*(.{2,120}?)\s*\|\s*(bicycle|motorcycle|car|van|truck|other)$/i);
    if (!join) {
      await sendShopText(phoneNumberId, connection.token, String(message.from),
        "Usajili wa courier: COURIER JIUNGE | Jina | Eneo | Aina ya chombo\nMfano: COURIER JIUNGE | Juma | Kinondoni | motorcycle");
      return;
    }
    const registered = await admin.rpc("whatsapp_courier_register", {
      p_sender_hash: senderHash,p_display_name: join[1].trim(),
      p_service_area: join[2].trim(),p_vehicle_type: join[3].toLowerCase(),
    });
    if (registered.error) throw new Error("whatsapp_courier_registration_failed");
    await sendShopText(phoneNumberId, connection.token, String(message.from),
      "Usajili wa courier umekamilika.\nJina: " + registered.data.display_name +
      "\nEneo: " + registered.data.service_area + "\nChombo: " + registered.data.vehicle_type +
      "\nTuma KAZI kuona delivery ulizopangiwa.");
    return;
  }

  if (courierProfile) {
    let courierReply = "";
    if (/^(KAZI|KAZI ZANGU|MY JOBS)$/i.test(incomingText)) {
      const jobs = await admin.rpc("whatsapp_courier_jobs", { p_sender_hash: senderHash });
      if (jobs.error) throw new Error("whatsapp_courier_jobs_failed");
      const rows = Array.isArray(jobs.data) ? jobs.data : [];
      courierReply = rows.length ? "KAZI ZAKO ZA DELIVERY\n" + rows.map((job: any) =>
        job.order_reference + " — " + job.delivery_status +
        (job.delivery_location_name ? "\nEneo: " + job.delivery_location_name : "") +
        (job.delivery_location_address ? "\nAnwani: " + job.delivery_location_address : "") +
        (job.delivery_note ? "\nMaelekezo: " + job.delivery_note : "")
      ).join("\n\n") : "Huna kazi za delivery ulizopangiwa kwa sasa.";
    } else {
      const accept = incomingText.match(/^(KUBALI|NIMEPOKEA)\s+([A-Z0-9_-]{3,80})$/i);
      const update = incomingText.match(/^(NIMECHUKUA|NIKO\s+NJIANI|NIMEFIKISHA|IMESHINDIKANA)\s+([A-Z0-9_-]{3,80})$/i);
      if (accept) {
        const result = await admin.rpc("whatsapp_courier_accept_job", {
          p_sender_hash: senderHash,p_order_reference: accept[2],p_request_id: await whatsappMessageRequestId(senderHash, String(message.id || ""), "courier-accept"),
        });
        courierReply = result.error ? "Sijaweza kukubali kazi hiyo. Hakikisha umepewa oda hiyo." :
          "Umekubali delivery " + accept[2] + ". Tuma NIMECHUKUA " + accept[2] + " utakapoichukua.";
      } else if (update) {
        const action = update[1].toUpperCase();
        const next = action === "NIMECHUKUA" ? "picked_up" :
          action === "NIKO NJIANI" ? "in_transit" :
          action === "NIMEFIKISHA" ? "delivered" : "failed";
        const result = await admin.rpc("whatsapp_courier_update_status", {
          p_sender_hash: senderHash,p_order_reference: update[2],p_new_status: next,p_request_id: await whatsappMessageRequestId(senderHash, String(message.id || ""), "courier-status:" + next),
        });
        courierReply = result.error ? "Mabadiliko hayakukubaliwa. Hakikisha hatua ya awali imekamilika na oda imepangiwa wewe." :
          "Delivery " + update[2] + " imesasishwa: " + next + ".";
      }
    }
    if (!courierReply && /^(COURIER|KAZI|KUBALI|NIMEPOKEA|NIMECHUKUA|NIKO\s+NJIANI|NIMEFIKISHA|IMESHINDIKANA)\b/i.test(incomingText)) {
      courierReply = "HUDUMA ZA COURIER\nKAZI — kuona kazi zako\nKUBALI REJEA — kukubali kazi\nNIMECHUKUA REJEA — kuchukua mzigo\nNIKO NJIANI REJEA — kuanza safari\nNIMEFIKISHA REJEA — kuthibitisha kufikisha\nIMESHINDIKANA REJEA — kuripoti tatizo";
    }
    if (courierReply) {
      await sendShopText(phoneNumberId, connection.token, String(message.from), courierReply);
      return;
    }
  }

  const eventType = String(message.type || "unknown");
  let responseText = "";
  if (eventType === "interactive" && String(message.interactive?.type || "") === "nfm_reply") {
    await sendShopText(phoneNumberId, connection.token, String(message.from),
      customerLanguage === "en"
        ? "This checkout form is no longer used. Please send your order again; payment is arranged directly with the shop."
        : "Fomu hii ya zamani haitumiki tena. Tafadhali tuma oda yako upya; malipo mnakubaliana moja kwa moja na duka.");
    return;
  }

  if (eventType === "order") {
    const orderResult = await createOrderFromWhatsApp(message, value, connection, customerLanguage);
    await sendShopText(phoneNumberId, connection.token, String(message.from), orderResult.text);
    if (orderResult.orderId) {
        const locationSession = await admin.rpc("whatsapp_begin_order_delivery_location", {
          p_shop_id: connection.shop_id,
          p_order_id: orderResult.orderId,
          p_phone_number_id: phoneNumberId,
          p_sender_hash: senderHash,
        });
        if (locationSession.error) {
          console.error("WhatsApp delivery location session failed:", locationSession.error.message);
          await sendShopText(phoneNumberId, connection.token, String(message.from),
            customerLanguage === "en" ? "Your order was saved, but we could not request your location. Please contact the shop to arrange delivery." : "Oda yako imehifadhiwa. Kwa sasa hatujaweza kufungua ombi la eneo; tafadhali wasiliana na duka ili kupanga delivery.");
        } else {
          try {
            await sendShopLocationRequest(phoneNumberId, connection.token, String(message.from), connection.shop_name, customerLanguage);
          } catch (error) {
            console.error("WhatsApp delivery location request could not be sent:", String(error));
            await sendShopText(phoneNumberId, connection.token, String(message.from),
              customerLanguage === "en" ? "Your order was saved, but the location request failed. Please message the shop to arrange delivery." : "Oda yako imehifadhiwa. Ombi la kutuma eneo halijafanikiwa; tafadhali tuma ujumbe kwa duka ili kupanga delivery.");
          }
        }
    }
    await sendShopButtons(phoneNumberId, connection.token, String(message.from), (customerLanguage === "en" ? "What would you like to do next?" : "Ungependa kuendelea na nini?"), [
      { id: "KHAN_TRACK_ORDERS", title: customerLanguage === "en" ? "Track orders" : "Fuatilia oda" },
      { id: "KHAN_MY_CREDIT", title: customerLanguage === "en" ? "My account" : "Deni langu" },
      { id: "KHAN_CATALOG", title: customerLanguage === "en" ? "Shop again" : "Nunua tena" },
    ]);
    return;
  }

  if (eventType === "location") {
    const latitude = Number(message.location?.latitude);
    const longitude = Number(message.location?.longitude);
    if (!Number.isFinite(latitude) || !Number.isFinite(longitude) ||
        latitude < -90 || latitude > 90 || longitude < -180 || longitude > 180) {
      await sendShopText(phoneNumberId, connection.token, String(message.from),
        customerLanguage === "en" ? "We could not read that location. Please tap the location-sharing button again." : "Eneo halikusomeka. Tafadhali gusa tena kitufe cha kutuma eneo.");
      return;
    }
    const locationResult = await admin.rpc("whatsapp_complete_order_delivery_location", {
      p_phone_number_id: phoneNumberId,
      p_sender_hash: senderHash,
      p_latitude: latitude,
      p_longitude: longitude,
      p_location_name: message.location?.name ? String(message.location.name).slice(0,200) : null,
      p_location_address: message.location?.address ? String(message.location.address).slice(0,500) : null,
    });
    if (locationResult.error) {
      const detail = locationResult.error.message || "";
      if (detail.includes("No active delivery location request")) {
        await sendShopText(phoneNumberId, connection.token, String(message.from),
          customerLanguage === "en" ? "I could not find an active location request for an order. If you have already ordered, contact the shop and ask them to send a new location request." : "Sijaona ombi hai la eneo linalohusishwa na oda. Kama tayari umeagiza, tafadhali wasiliana na duka ili wakutumie ombi jipya la eneo.");
        return;
      }
      console.error("WhatsApp delivery location save failed:", detail);
      throw new Error("whatsapp_delivery_location_save_failed");
    }
    const locationOrder = Array.isArray(locationResult.data) ? locationResult.data[0] : locationResult.data;
    await sendShopText(phoneNumberId, connection.token, String(message.from),
      (customerLanguage === "en" ? "Thank you! Your location has been saved for order " : "Asante! Eneo lako limehifadhiwa kwa oda ") + String(locationOrder?.order_reference || "") +
      (customerLanguage === "en" ? ". The shop will confirm delivery and its cost before completing the handover." : ". Duka litathibitisha delivery na gharama yake kabla ya kukamilisha makabidhiano."));
    return;
  }

  let incoming = "";
  if (eventType === "text") incoming = String(message.text?.body || "").trim();
  if (eventType === "interactive") {
    incoming = String(
      message.interactive?.button_reply?.id ||
      message.interactive?.button_reply?.title ||
      message.interactive?.list_reply?.id ||
      message.interactive?.list_reply?.title || ""
    ).trim();
  }
  if (eventType === "button") {
    incoming = String(message.button?.payload || message.button?.text || "").trim();
  }

  if (/^(KHAN_LANGUAGE|LUGHA|LANGUAGE)$/i.test(incoming)) {
    await sendShopButtons(phoneNumberId, connection.token, String(message.from),
      customerLanguage === "en" ? "Choose your preferred language:" : "Chagua lugha unayopendelea:",
      [
        { id: "KHAN_LANG_SW", title: "Kiswahili" },
        { id: "KHAN_LANG_EN", title: "English" },
      ]);
    return;
  }

  if (/^(KHAN_LANG_EN|ENGLISH)$/i.test(incoming)) {
    const saved = await admin.schema("private").rpc("whatsapp_set_customer_language", {
      p_phone_number_id: phoneNumberId, p_sender_hash: senderHash, p_language: "en",
    });
    if (saved.error || saved.data !== true) throw new Error("customer_language_save_failed");
    customerLanguage = "en";
    await sendShopText(phoneNumberId, connection.token, String(message.from),
      "Your language is now English. Send MENU any time to open your services.");
    await sendShopCustomerMenu(phoneNumberId, connection.token, String(message.from), connection.shop_name, customerLanguage);
    return;
  }

  if (/^(KHAN_LANG_SW|KISWAHILI)$/i.test(incoming)) {
    const saved = await admin.schema("private").rpc("whatsapp_set_customer_language", {
      p_phone_number_id: phoneNumberId, p_sender_hash: senderHash, p_language: "sw",
    });
    if (saved.error || saved.data !== true) throw new Error("customer_language_save_failed");
    customerLanguage = "sw";
    await sendShopText(phoneNumberId, connection.token, String(message.from),
      "Lugha yako sasa ni Kiswahili. Tuma MENYU wakati wowote kuona huduma zako.");
    await sendShopCustomerMenu(phoneNumberId, connection.token, String(message.from), connection.shop_name, customerLanguage);
    return;
  }

  if (/^(KHAN_MY_CREDIT|DENI LANGU|AKAUNTI|ACCOUNT)$/i.test(incoming)) {
    const customerPhone = String(message.from || "").replace(/\D/g, "");
    if (!/^[0-9]{8,15}$/.test(customerPhone) || !senderHashSecret) {
      await sendShopText(phoneNumberId, connection.token, String(message.from),
        "Sijaweza kuthibitisha namba yako ya WhatsApp. Tafadhali jaribu tena.");
      return;
    }
    const customerPhoneHash = await hmac(senderHashSecret, "customer-credit:" + customerPhone);
    const credit = await admin.rpc("whatsapp_customer_credit_statement", {
      p_phone_number_id: phoneNumberId,
      p_customer_phone_hash: customerPhoneHash,
    });
    if (credit.error) {
      console.error("WhatsApp customer credit statement failed:", credit.error.message);
      await sendShopText(phoneNumberId, connection.token, String(message.from),
        customerLanguage === "en" ? "Sorry, we cannot retrieve your account statement right now. Please try again later." : "Samahani, hatujaweza kupata taarifa ya akaunti yako kwa sasa. Jaribu tena baadaye.");
      return;
    }
    const statement = credit.data || {};
    if (!statement.found) {
      await sendShopText(phoneNumberId, connection.token, String(message.from),
        (customerLanguage === "en" ? "No credit account is registered for this number at " : "Hakuna akaunti ya deni iliyosajiliwa kwa namba hii kwenye ") + connection.shop_name + ".");
      return;
    }
    const entries = Array.isArray(statement.entries) ? statement.entries : [];
    const history = entries.map((entry: any) =>
      (entry.entry_type === "charge" ? (customerLanguage === "en" ? "Credit charge" : "Deni") : (customerLanguage === "en" ? "Historical adjustment" : "Marekebisho ya kihistoria")) +
      ": " + money(entry.amount, statement.currency)
    );
    const balance = Number(statement.outstanding || 0);
    const response = [
      (customerLanguage === "en" ? "ACCOUNT STATEMENT · " : "TAARIFA YA AKAUNTI · ") + connection.shop_name,
      (customerLanguage === "en" ? "Customer: " : "Mteja: ") + String(statement.customer_name || (customerLanguage === "en" ? "Customer" : "Mteja")),
      (customerLanguage === "en" ? "Outstanding balance: " : "Salio la deni: ") + money(balance, statement.currency),
      "",
      customerLanguage === "en" ? "Recent history:" : "Historia ya karibuni:",
      ...(history.length ? history : [customerLanguage === "en" ? "No transactions yet." : "Hakuna miamala bado."]),
      "",
      customerLanguage === "en" ? "For payments or account corrections, contact the shop. Never share your PIN or OTP here." : "Kwa malipo au marekebisho ya kumbukumbu, wasiliana na duka. Usitume PIN au OTP hapa.",
    ].join("\n");
    await sendShopText(phoneNumberId, connection.token, String(message.from), response);
    await sendShopButtons(phoneNumberId, connection.token, String(message.from),
      customerLanguage === "en" ? "What would you like to do next?" : "Ungependa kufanya nini sasa?", [
      { id: "KHAN_TRACK_ORDERS", title: customerLanguage === "en" ? "Track orders" : "Fuatilia oda" },
      { id: "KHAN_CATALOG", title: customerLanguage === "en" ? "Shop again" : "Nunua tena" },
      { id: "KHAN_SHOP_HELP", title: customerLanguage === "en" ? "Help" : "Msaada" },
    ]);
    return;
  }

  if (/^(KHAN_TRACK_ORDERS|TRACK_ORDERS|FUATILIA_ODA)$/i.test(incoming)) {
    const tracking = await admin.rpc("whatsapp_customer_delivery_tracking", {
      p_phone_number_id: phoneNumberId,
      p_customer_phone: String(message.from),
    });
    if (tracking.error) {
      console.error("WhatsApp customer order tracking failed:", tracking.error.message);
      await sendShopText(phoneNumberId, connection.token, String(message.from),
        customerLanguage === "en" ? "Sorry, we cannot retrieve your orders right now. Please try again shortly." : "Samahani, hatujaweza kupata taarifa za oda kwa sasa. Tafadhali jaribu tena baada ya muda mfupi.");
      return;
    }
    const orders = Array.isArray(tracking.data) ? tracking.data : [];
    if (orders.length === 0) {
      await sendShopText(phoneNumberId, connection.token, String(message.from),
        (customerLanguage === "en" ? "No orders are linked to this number at " : "Bado hatujapata oda iliyounganishwa na namba hii kwenye ") + connection.shop_name + ".");
      return;
    }
    const deliveryLabels: Record<string,string> = {
      not_started: customerLanguage === "en" ? "Delivery not started" : "Delivery haijaanza",
      preparing: customerLanguage === "en" ? "Preparing" : "Inaandaliwa",
      ready_for_pickup: customerLanguage === "en" ? "Ready for pickup" : "Tayari kuchukuliwa",
      assigned: customerLanguage === "en" ? "Courier assigned" : "Courier amepangiwa",
      picked_up: customerLanguage === "en" ? "Picked up" : "Courier amechukua",
      in_transit: customerLanguage === "en" ? "In transit" : "Ipo njiani",
      delivered: customerLanguage === "en" ? "Delivered" : "Imefikishwa",
      failed: customerLanguage === "en" ? "Delivery issue" : "Delivery imekwama",
      returned: customerLanguage === "en" ? "Returned" : "Imerejeshwa",
    };
    const lines = orders.map((order: any, index: number) =>
      String(index + 1) + ". " + order.order_reference +
      (customerLanguage === "en" ? " — Order: " : " — Oda: ") + statusText(order.order_status, customerLanguage) +
      (customerLanguage === "en" ? " — Delivery: " : " — Delivery: ") + (deliveryLabels[order.delivery_status] || (customerLanguage === "en" ? "Unknown" : "Haijulikani")) +
      (order.courier_name ? " · Courier: " + order.courier_name : "") +
      " — " + money(order.total_amount, order.currency)
    );
    await sendShopText(phoneNumberId, connection.token, String(message.from),
      (customerLanguage === "en" ? "YOUR RECENT ORDERS · " : "ODA ZAKO ZA KARIBUNI · ") + connection.shop_name + "\n\n" +
      lines.join("\n") +
      (customerLanguage === "en" ? "\n\nOrder status is updated here after the shop confirms or completes your order." : "\n\nHali ya oda huonyeshwa hapa baada ya duka kufanya uthibitisho au kukamilisha oda."));
    await sendShopButtons(phoneNumberId, connection.token, String(message.from),
      customerLanguage === "en" ? "What would you like to do next?" : "Ungependa kufanya nini sasa?", [
      { id: "KHAN_CATALOG", title: customerLanguage === "en" ? "Shop again" : "Nunua tena" },
      { id: "KHAN_SHOP_HELP", title: customerLanguage === "en" ? "Get help" : "Pata msaada" },
    ]);
    return;
  }

  if (/^(KHAN_SHOP_HELP|HELP|MSAADA)$/i.test(incoming)) {
    await sendShopText(
      phoneNumberId,
      connection.token,
      String(message.from),
      customerLanguage === "en"
        ? "Help for " + connection.shop_name + ":\n1. Open the catalogue to browse products.\n2. Add products to your WhatsApp cart.\n3. Send your cart to place an order.\n4. For product or delivery issues, message the shop."
        : "Msaada wa " + connection.shop_name + ":\n1. Fungua katalogi kuona bidhaa.\n2. Ongeza bidhaa kwenye kikapu cha WhatsApp.\n3. Tuma kikapu kukamilisha oda.\n4. Kwa tatizo la bidhaa au delivery, tuma ujumbe huu kwa duka."
    );
    return;
  }

  if (/^(KHAN_SHOP_MENU|MENU|MENYU|HI|HELLO|HABARI)$/i.test(incoming)) {
    await sendShopCustomerMenu(phoneNumberId, connection.token, String(message.from), connection.shop_name, customerLanguage);
    return;
  }

  if (/^(KHAN_CATALOG|KHAN_CATALOG_RETRY|KATALOGI|CATALOG|BIDHAA|PRODUCTS)$/i.test(incoming)) {
    if (connection.catalog_id && connection.catalog_status === "ready") {
      await sendShopCatalog(phoneNumberId, connection.token, String(message.from), String(connection.shop_id), String(connection.catalog_id), connection.shop_name, customerLanguage);
    } else {
      await sendShopUnavailableMenu(phoneNumberId, connection.token, String(message.from), connection.shop_name, customerLanguage);
    }
    return;
  }

  if (connection.catalog_id && connection.catalog_status === "ready") {
    await sendShopCatalog(phoneNumberId, connection.token, String(message.from), String(connection.shop_id), String(connection.catalog_id), connection.shop_name, customerLanguage);
  } else {
    await sendShopUnavailableMenu(phoneNumberId, connection.token, String(message.from), connection.shop_name, customerLanguage);
  }
}

async function sendManagerMenu(recipient: string, language: "sw" | "en" = "sw", role: "owner" | "manager" | "staff" = "owner"): Promise<void> {
  if (!accessToken || !assistantPhoneNumberId || !/^v[0-9]+\\.[0-9]+$/.test(graphVersion)) {
    throw new Error("whatsapp_manager_menu_sender_not_configured");
  }
  const en = language === "en";
  const rows = [
    { id: "KM_SUMMARY", title: en ? "Overview" : "Muhtasari", description: en ? "Sales, orders and business status." : "Mauzo, oda na hali ya biashara." },
    { id: "KM_PRODUCTS", title: en ? "My products" : "Bidhaa zangu", description: en ? "Product list and categories." : "Orodha ya bidhaa na makundi." },
    { id: "KM_ORDERS", title: en ? "Orders" : "Oda", description: en ? "Recent orders and their status." : "Oda za karibuni na hali zake." },
    { id: "KM_STOCK", title: "Stock", description: en ? "On-hand, reserved and available stock." : "Stock iliyopo, iliyohifadhiwa na inayopatikana." },
    { id: "KM_ADD_PRODUCT", title: en ? "Add product" : "Ongeza bidhaa", description: en ? "Add a name, price and product image." : "Weka jina, bei na picha ya bidhaa." },
    { id: "KM_CHANGE_PRICE", title: en ? "Change price" : "Badili bei", description: en ? "Update a price with secure confirmation." : "Sasisha bei kwa uthibitisho salama." },
    { id: "KM_DELIVERY", title: "Delivery", description: en ? "Assign a courier and track deliveries." : "Panga courier na fuatilia usafirishaji." },
    { id: "KM_STAFF", title: en ? "Staff" : "Wafanyakazi", description: en ? "Manage your team and shop permissions." : "Dhibiti timu na ruhusa za duka." },
    { id: "KM_PURCHASES", title: en ? "Purchases" : "Manunuzi", description: en ? "Suppliers, purchase orders and stock." : "Suppliers, oda za manunuzi na stoo." },
    { id: "KM_MORE", title: en ? "More services" : "Huduma zaidi", description: en ? "Credit, reports, branches, campaigns and settings." : "Madeni, ripoti, matawi, kampeni na mipangilio." },
  ];
  const visibleRows = role === "staff"
    ? rows.filter((row) => ["KM_SUMMARY", "KM_PRODUCTS", "KM_ORDERS", "KM_STOCK"].includes(row.id))
    : rows;
  const response = await fetch(
    await graphRequestUrl(graphVersion + "/" + assistantPhoneNumberId + "/messages", accessToken),
    {
      method: "POST",
      headers: { "Authorization": "Bearer " + accessToken, "Content-Type": "application/json" },
      body: JSON.stringify({
        messaging_product: "whatsapp", recipient_type: "individual", to: recipient, type: "interactive",
        interactive: {
          type: "list",
          header: { type: "text", text: "KHAN DIGITAL" },
          body: { text: en
            ? "Choose a service to manage your shop. Price and order changes require confirmation before they are applied."
            : "Chagua huduma ya kusimamia duka lako. Mabadiliko ya bei na oda yatahitaji uthibitisho kabla ya kutekelezwa." },
          footer: { text: "WhatsApp Store Manager" },
          action: {
            button: en ? "Open menu" : "Fungua menyu",
            sections: [{
              title: en ? "Shop services" : "Huduma za duka",
              rows: visibleRows,
            }],
          },
        },
      }),
      signal: AbortSignal.timeout(20000),
    },
  );
  if (!response.ok) {
    await handleMerchantGraphFailure(phoneNumberId, response, "WhatsApp merchant manager menu failed:");
    throw new Error("whatsapp_manager_menu_send_failed");
  }
}
async function handleAssistantProductImage(senderHash: string, message: any, mediaAccessToken = accessToken): Promise<string> {
  if (!mediaAccessToken || !senderHashSecret) return "Huduma ya kupokea picha haijasanidiwa kwa sasa.";
  const pending = await admin.rpc("whatsapp_manager_pending_product_image", { p_sender_hash: senderHash });
  if (pending.error) return "Ili kuongeza picha, hakikisha namba hii imeunganishwa kama mmiliki, meneja au mfanyakazi mwenye ruhusa.";
  const session = Array.isArray(pending.data) ? pending.data[0] : pending.data;
  if (!session?.session_id || !session?.shop_id) {
    return "Sijaona bidhaa inayosubiri picha. Kwanza ongeza bidhaa na uthibitishe, kisha tuma picha yake ndani ya dakika 30.";
  }
  const mediaId = String(message.image?.id || "");
  if (!/^[A-Za-z0-9_-]{1,128}$/.test(mediaId)) return "Picha haikutambulika. Tafadhali itume tena kama picha ya kawaida.";
  const metadataResponse = await fetch(
    await graphRequestUrl(graphVersion + "/" + encodeURIComponent(mediaId), mediaAccessToken),
    { headers: { Authorization: "Bearer " + mediaAccessToken }, signal: AbortSignal.timeout(20000) },
  );
  if (!metadataResponse.ok) throw new Error("whatsapp_product_media_metadata_failed");
  const media: any = await metadataResponse.json().catch(() => ({}));
  const mime = String(media.mime_type || "");
  if (!["image/jpeg", "image/png", "image/webp"].includes(mime)) return "Picha lazima iwe JPG, PNG au WEBP. Tuma picha inayokidhi aina hizi.";
  if (Number(media.file_size || 0) > 5242880) return "Picha imezidi 5 MB. Punguza ukubwa kisha tuma tena.";
  if (!media.url || typeof media.url !== "string") throw new Error("whatsapp_product_media_url_missing");
  const mediaUrl = new URL(media.url);
  if (mediaUrl.protocol !== "https:" ||
      !(mediaUrl.hostname === "lookaside.fbsbx.com" || mediaUrl.hostname.endsWith(".fbcdn.net") || mediaUrl.hostname.endsWith(".facebook.com"))) {
    throw new Error("whatsapp_product_media_host_invalid");
  }
  const download = await fetch(media.url, {
    headers: { Authorization: "Bearer " + mediaAccessToken },signal: AbortSignal.timeout(25000),
  });
  if (!download.ok) throw new Error("whatsapp_product_media_download_failed");
  const bytes = new Uint8Array(await download.arrayBuffer());
  if (bytes.byteLength < 12 || bytes.byteLength > 5242880) return "Ukubwa wa picha haukubaliki. Tuma picha isiyozidi 5 MB.";
  const responseMime = (download.headers.get("content-type") || "").split(";")[0].trim().toLowerCase();
  if (responseMime && responseMime !== mime) return "Aina ya picha haijathibitishwa. Tuma JPG, PNG au WEBP tena.";
  const jpeg = mime === "image/jpeg" && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff;
  const png = mime === "image/png" && bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47;
  const webp = mime === "image/webp" && String.fromCharCode(...bytes.slice(0,4)) === "RIFF" &&
    String.fromCharCode(...bytes.slice(8,12)) === "WEBP";
  if (!jpeg && !png && !webp) return "Faili halionekani kuwa picha halali ya aina iliyotajwa. Tuma picha nyingine.";
  const extension = mime === "image/jpeg" ? "jpg" : mime === "image/png" ? "png" : "webp";
  const storagePath = String(session.shop_id) + "/" + crypto.randomUUID() + "." + extension;
  const upload = await admin.storage.from("product-images").upload(storagePath, bytes, {
    contentType: mime,upsert: false,cacheControl: "31536000",
  });
  if (upload.error) throw new Error("whatsapp_product_image_storage_upload_failed");
  const publicUrl = admin.storage.from("product-images").getPublicUrl(storagePath).data.publicUrl;
  const completed = await admin.rpc("whatsapp_manager_complete_product_image", {
    p_sender_hash: senderHash,p_session_id: session.session_id,p_storage_path: storagePath,
    p_public_url: publicUrl,p_content_type: mime,p_file_size: bytes.byteLength,
  });
  if (completed.error || completed.data?.success !== true) {
    const removed = await admin.storage.from("product-images").remove([storagePath]);
    if (removed.error) console.error("Orphan product image cleanup failed:", removed.error.message);
    if (completed.data?.reason === "image_session_expired") return "Muda wa kupokea picha umeisha. Anzisha tena kuongeza picha ya bidhaa.";
    throw new Error("whatsapp_product_image_record_failed");
  }
  await triggerCatalogSync(String(session.shop_id));
  return "Picha ya bidhaa imehifadhiwa na kuunganishwa na " + String(completed.data.product_name) +
    ". Usawazishaji wa katalogi ya WhatsApp umeanzishwa.";
}


function localizeManagerResponse(text: string, language: "sw" | "en"): string {
  if (language !== "en") return text;
  const phrases: Array<[string,string]> = [
    ["RIPOTI YA BIASHARA · SIKU 7 ZILIZOPITA","BUSINESS REPORT · LAST 7 DAYS"],
    ["MUHTASARI WA ","OVERVIEW · "],["BIDHAA ZA KARIBUNI","RECENT PRODUCTS"],
    ["MANUNUZI YA DUKA","SHOP PURCHASE ORDERS"],["MAOMBI YA MANUNUZI YA MATAWI","BRANCH PURCHASE REQUESTS"],
    ["MAHITAJI YALIYOKUSANYWA","AGGREGATED DEMAND"],["RUHUSA ZA MATAWI","BRANCH ACCESS"],
    ["MAPENDEKEZO YA UGAVI WA MATAWI","BRANCH STOCK ALLOCATION SUGGESTIONS"],
    ["HAMISHA STOCK","MOVE STOCK"],["MAPENGO BAADA YA UGAVI","GAPS AFTER ALLOCATION"],
    ["OMBI LA UHAMISHO LIMEUNDWA","STOCK TRANSFER REQUEST CREATED"],
    ["STOCK IMETOKA GHALA LA CHANZO","STOCK DISPATCHED FROM SOURCE WAREHOUSE"],
    ["UPokeaji WA UGAVI UMEREKODIWA ✓","TRANSFER RECEIPT RECORDED ✓"],
    ["BIDHAA IMEONGEZWA KWENYE OMBI ✓","PRODUCT ADDED TO REQUEST ✓"],
    ["OMBI LIMETUMWA KWA IDHINI ✓","REQUEST SUBMITTED FOR APPROVAL ✓"],
    ["Bidhaa zote:","Total products:"],["Bidhaa zinazopatikana:","Available products:"],
    ["Oda zote:","Total orders:"],["Oda zinazosubiri:","Pending orders:"],["Oda za leo:","Today's orders:"],
    ["Zinazosubiri:","Pending:"],["Zilizothibitishwa:","Confirmed:"],["Zilizokamilika:","Completed:"],
    ["Zilizoghairiwa:","Cancelled:"],["Thamani ya oda zilizothibitishwa/kukamilika:","Value of confirmed/completed orders:"],
    ["Malipo yaliyothibitishwa:","Verified payments:"],["Thamani ya oda ambazo bado hazijathibitishwa kulipwa:","Orders not yet confirmed as paid:"],
    ["Deni la wateja lililobaki (jumla):","Outstanding customer credit (total):"],
    ["Rejea:","Reference:"],["Bidhaa:","Product:"],["Hali:","Status:"],["Eneo:","Location:"],
    ["Makadirio:","Estimate:"],["Iliyobaki:","Remaining:"],["Stock iliyopo:","Current stock:"],
    ["Hakuna wafanyakazi waliounganishwa.","No staff members are linked yet."],
    ["TIMU YA DUKA","SHOP TEAM"],["Bado hujaongeza bidhaa kwenye duka lako.","You have not added any products to your shop yet."],
    ["Hakuna ombi lililo wazi.","There are no open requests."],
    ["BIASHARA · SIKU 7","BUSINESS · LAST 7 DAYS"],
    ["Bidhaa zinazofuatiliwa:","Tracked products:"],
    ["Iliyopo:","On hand:"],
    ["Imehifadhiwa kwa oda:","Reserved for orders:"],
    ["Inayopatikana:","Available:"],
    ["Stock ndogo:","Low stock:"],
    ["Imeisha:","Out of stock:"],
    ["STOCK: Mmiliki hajakupa ruhusa ya eneo la stock.","STOCK: The owner has not assigned you a stock location."],
    ["Oda zilizothibitishwa:","Confirmed orders:"],
    ["Oda zilizokamilika:","Completed orders:"],
    ["Thamani ya oda zilizoendelea:","Value of confirmed/completed orders:"],
  ];
  // Translate only whole line labels/headings. Never rewrite arbitrary substrings
  // inside merchant-entered product names, shop names, addresses or notes.
  const output=text.split("\\n").map((originalLine) => {
    let line=originalLine;
    for(const [sw,en] of phrases) {
      if(line===sw) { line=en; break; }
      if(line.startsWith(sw)) { line=en+line.slice(sw.length); break; }
    }
    return line.replace(/ · Inapatikana$/," · Available")
      .replace(/ · Haipatikani$/," · Unavailable");
  }).join("\\n");
  return output;
}

async function saveEncryptedMerchantContact(shopId: string, senderHash: string, senderPhone: string): Promise<boolean> {
  const encodedKey = Deno.env.get("WHATSAPP_RECIPIENT_ENCRYPTION_KEY") || "";
  if (!encodedKey) return false;
  const normalizedPhone = String(senderPhone || "").replace(/\\D/g, "");
  if (!/^[0-9]{8,15}$/.test(normalizedPhone)) return false;
  let rawKey: Uint8Array;
  try { const binary = atob(encodedKey); rawKey = Uint8Array.from(binary, (c) => c.charCodeAt(0)); }
  catch { throw new Error("merchant_contact_encryption_key_invalid"); }
  if (rawKey.length !== 32) throw new Error("merchant_contact_encryption_key_invalid");
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const key = await crypto.subtle.importKey("raw", rawKey, { name: "AES-GCM" }, false, ["encrypt"]);
  const ciphertext = new Uint8Array(await crypto.subtle.encrypt(
    { name: "AES-GCM", iv: nonce, additionalData: new TextEncoder().encode("khan-digital-merchant-contact:v1") },
    key, new TextEncoder().encode(normalizedPhone),
  ));
  const saved = await admin.schema("private").rpc("whatsapp_save_merchant_contact_ciphertext", {
    p_shop_id: shopId, p_sender_hash: senderHash,
    p_phone_ciphertext: "\\\\x" + Array.from(ciphertext).map((b) => b.toString(16).padStart(2, "0")).join(""),
    p_phone_nonce: "\\\\x" + Array.from(nonce).map((b) => b.toString(16).padStart(2, "0")).join(""),
    p_key_version: Deno.env.get("WHATSAPP_RECIPIENT_ENCRYPTION_KEY_VERSION") || "v1",
  });
  if (saved.error) throw new Error("merchant_contact_secure_save_failed");
  return saved.data?.success === true;
}

async function whatsappMessageRequestId(senderHash: string, idempotencyKey: string, scope: string): Promise<string> {
  const digest = await sha256(senderHash + ":" + scope + ":" + (idempotencyKey || crypto.randomUUID()));
  const hex = digest.slice(0, 32);
  return hex.slice(0, 12) + "4" + hex.slice(13, 16) + "a" + hex.slice(17, 32);
}

async function handleCommand(senderHash: string, input: string, idempotencyKey = "", senderPhone = ""): Promise<string> {
  const message = cleanText(input);
  if (/^(STOP|STOP ALERTS|ACHA ARIFA|ZIMA ARIFA)$/i.test(message)) {
    const consent = await admin.schema("private").rpc("whatsapp_set_merchant_alert_consent", {
      p_sender_hash: senderHash, p_enabled: false,
    });
    if (consent.error) throw new Error("merchant_alert_consent_opt_out_failed");
    return consent.data?.success
      ? "Taarifa za oda mpya zimesitishwa kwenye WhatsApp hii. Unaweza kujiunga tena kwa kutuma ARIFA ODA ON."
      : "Hakuna ruhusa hai ya kupokea taarifa za oda kwenye WhatsApp hii.";
  }
  const alertConsentMatch = message.match(/^ARIFA\s+ODA\s+(ON|OFF)$/i);
  if (alertConsentMatch) {
    const consent = await admin.schema("private").rpc("whatsapp_set_merchant_alert_consent", {
      p_sender_hash: senderHash, p_enabled: alertConsentMatch[1].toUpperCase() === "ON",
    });
    if (consent.error) throw new Error("merchant_alert_consent_update_failed");
    if (!consent.data?.success && consent.data?.reason === "contact_not_captured") return "Mawasiliano salama bado hayajawekwa. Unganisha namba tena baada ya usanidi kukamilika.";
    if (!consent.data?.success) return "Akaunti ya WhatsApp haijaunganishwa na duka.";
    return alertConsentMatch[1].toUpperCase() === "ON"
      ? "Umejiunga kupokea taarifa za oda mpya kwenye WhatsApp hii. Tuma ARIFA ODA OFF kusitisha."
      : "Taarifa za oda mpya zimesitishwa kwa WhatsApp hii.";
  }
  const operatorJoinMatch = message.match(/^JIUNGE\s+([0-9]{8})$/i);
  if (operatorJoinMatch) {
    const joined = await admin.rpc("whatsapp_complete_operator_invite", {
      p_code_hash: await sha256(operatorJoinMatch[1]),
      p_sender_hash: senderHash,
    });
    if (joined.error) throw new Error("whatsapp_operator_invite_accept_failed");
    if (!joined.data?.linked) {
      if (joined.data?.reason === "wrong_sender") return "Msimbo huu umetolewa kwa namba nyingine ya WhatsApp. Tumia namba uliyoalikwa nayo.";
      return "Mwaliko haupo tena, umeisha muda wake au tayari umetumika. Muombe mmiliki atume mwaliko mpya.";
    }
    const contactSaved = await saveEncryptedMerchantContact(String(joined.data.shop_id || ""), senderHash, senderPhone);
    return "Karibu kwenye timu ya " + String(joined.data.display_name || "duka") +
      "! Umeunganishwa kama " + (joined.data.operator_role === "manager" ? "MENEJA" : "MFANYAKAZI") +
      ". " + (contactSaved ? "Ukitaka taarifa za oda mpya hapa, tuma ARIFA ODA ON. " : "Usanidi wa mawasiliano salama bado unasubiri. ") + "Tuma MENYU kuona huduma unazoruhusiwa kutumia.";
  }

  const linkMatch = message.match(/^(?:UNGANISHA|LINK)\s+([0-9]{10})$/i);

  if (linkMatch) {
    const codeHash = await sha256(linkMatch[1]);
    const result = await admin.rpc("whatsapp_complete_link", {
      p_code_hash: codeHash,
      p_sender_hash: senderHash,
    });
    if (result.error) throw new Error("whatsapp_link_failed");
    if (!result.data || result.data.linked !== true) {
      return "Msimbo si sahihi, umeisha muda wake au tayari umetumika. Ingia kwenye akaunti yako ya Khan Digital na tengeneza msimbo mpya.";
    }
    const contactSaved = await saveEncryptedMerchantContact(String(result.data.shop_id || ""), senderHash, senderPhone);
    return "Hongera! Namba yako imeunganishwa na duka la " + result.data.shop_name + ". " +
      (contactSaved ? "Ukitaka taarifa za oda mpya hapa, tuma ARIFA ODA ON. " : "Usanidi wa mawasiliano salama bado unasubiri. ") +
      "\\n\\nTuma MENYU kuona huduma.";
  }

  if (/^WAFANYAKAZI$/i.test(message)) {
    const listed = await admin.rpc("whatsapp_manager_list_operators", { p_sender_hash: senderHash });
    if (listed.error) {
      if ((listed.error.message || "").includes("Permission denied")) return "Orodha ya wafanyakazi inapatikana kwa mmiliki au meneja.";
      throw new Error("whatsapp_operator_list_failed");
    }
    const rows = Array.isArray(listed.data) ? listed.data : [];
    if (!rows.length) return "Hakuna wafanyakazi waliounganishwa.";
    return "TIMU YA DUKA\n" + rows.map((row: any, index: number) =>
      String(index + 1) + ". " + row.display_name + " — " + row.operator_role.toUpperCase() +
      " — " + row.status.toUpperCase() + " — ID ..." + row.sender_hint
    ).join("\n");
  }

  const inviteMatch = message.match(/^ONGEZA\s+MFANYAKAZI\s+(.{2,100}?)\s*\|\s*([+0-9() .-]{8,20})\s*\|\s*(manager|meneja|staff|mfanyakazi)$/i);
  if (inviteMatch) {
    if (!senderHashSecret) throw new Error("whatsapp_sender_hash_secret_missing");
    const phone = inviteMatch[2].replace(/\D/g, "");
    if (phone.length < 8 || phone.length > 15) return "Namba si sahihi. Tumia mfano: ONGEZA MFANYAKAZI Asha | 255712345678 | staff";
    const role = /^(manager|meneja)$/i.test(inviteMatch[3]) ? "manager" : "staff";
    const code = randomNumericCode(8);
    const invitedHash = await hmac(senderHashSecret, phone);
    const created = await admin.rpc("whatsapp_manager_create_operator_invite", {
      p_sender_hash: senderHash,p_invited_sender_hash: invitedHash,
      p_display_name: inviteMatch[1].trim(),p_operator_role: role,p_code_hash: await sha256(code),
    });
    if (created.error) {
      const detail = created.error.message || "";
      if (detail.includes("Only shop owner")) return "Mmiliki wa duka pekee ndiye anayeweza kuongeza wafanyakazi.";
      if (detail.includes("already an active operator")) return "Namba hiyo tayari ni sehemu ya timu ya duka.";
      return "Mwaliko haujatengenezwa. Hakiki namba na taarifa kisha jaribu tena.";
    }
    return "MWALIKO WA TIMU UMEUNDWA\nJina: " + inviteMatch[1].trim() +
      "\nNafasi: " + role.toUpperCase() +
      "\nMsimbo: " + code +
      "\nMuda: dakika 15\nMpe mfanyakazi msimbo huu. Atume JIUNGE " + code +
      " kwenda namba rasmi ya Khan Digital akiwa kwenye namba hiyo hiyo ya WhatsApp. Msimbo ni wa matumizi mara moja.";
  }

  const revokeMatch = message.match(/^ONDOA\s+MFANYAKAZI\s+([+0-9() .-]{8,20})$/i);
  if (revokeMatch) {
    if (!senderHashSecret) throw new Error("whatsapp_sender_hash_secret_missing");
    const phone = revokeMatch[1].replace(/\D/g, "");
    if (phone.length < 8 || phone.length > 15) return "Namba si sahihi.";
    const code = randomNumericCode(8);
    const prepared = await admin.rpc("whatsapp_manager_prepare_operator_revoke", {
      p_sender_hash:senderHash,p_target_sender_hash:await hmac(senderHashSecret,phone),
      p_confirmation_hash:await sha256(code),
    });
    if (prepared.error) {
      if ((prepared.error.message || "").includes("Only shop owner")) return "Mmiliki pekee ndiye anayeweza kuondoa wafanyakazi.";
      return "Sijaweza kupata mfanyakazi huyo hai. Namba ya mmiliki haiwezi kuondolewa.";
    }
    return "THIBITISHA KUONDOA MFANYAKAZI\nJina: " + (prepared.data.display_name || "Mfanyakazi") +
      "\nNafasi: " + prepared.data.operator_role +
      "\nTuma THIBITISHA " + code + " ndani ya dakika 5 ili kuondoa ruhusa. Tuma GHAIRI " + code + " kuacha.";
  }

  const contextResult = await admin.rpc("whatsapp_manager_context", {
    p_sender_hash: senderHash,
  });
  if (contextResult.error) throw new Error("whatsapp_operator_lookup_failed");
  const rows = Array.isArray(contextResult.data)
    ? contextResult.data
    : (contextResult.data ? [contextResult.data] : []);
  const operator = rows[0];

  if (!operator || !operator.shop_id) {
    return "Karibu Khan Digital. Ili kusimamia duka lako, ingia kwenye akaunti yako ya Khan Digital, fungua WhatsApp Manager na tengeneza msimbo wa kuunganisha. Kisha tuma UNGANISHA ikifuatiwa na msimbo huo.";
  }

  const currencyResult = await admin.rpc("whatsapp_manager_currency", {
    p_sender_hash: senderHash,
  });
  if (currencyResult.error || !currencyResult.data) throw new Error("whatsapp_currency_lookup_failed");
  const currency = String(currencyResult.data);


  const costValuationMatch = message.match(/^(?:GHARAMA|THAMANI YA STOCK)(?:\s+ENEO\s+(.{1,100}))?$/i);
  if (costValuationMatch) {
    const result = await admin.rpc("whatsapp_inventory_profit_intelligence", {
      p_sender_hash: senderHash,
      p_location_name: costValuationMatch[1]?.trim() || null,
    });
    if (result.error || result.data?.success !== true) {
      const detail = result.error?.message || "";
      if (detail.includes("Active owner or manager required")) return "Ripoti hii inapatikana kwa mmiliki au meneja wa duka pekee.";
      if (detail.includes("Inventory location not found")) return "Eneo halijapatikana. Hakiki jina la eneo kisha jaribu tena.";
      throw new Error("whatsapp_inventory_profit_intelligence_failed");
    }
    const report = result.data;
    const summary = report.summary || {};
    const items = Array.isArray(report.items) ? report.items : [];
    const supplierRows = Array.isArray(report.supplier_comparison) ? report.supplier_comparison : [];
    const lines = [
      "THAMANI YA STOCK NA FAIDA YA MAKADIRIO",
      "Duka: " + String(operator.shop_name || "Biashara"),
      "Eneo: " + (report.location === "ALL" ? "Maeneo yote" : report.location),
      "Stock iliyopo: " + Number(summary.stock_units || 0).toLocaleString("en-US") + " units",
      "Stock inayopatikana: " + Number(summary.available_units || 0).toLocaleString("en-US") + " units",
      "Thamani ya stock iliyopimika: " + money(summary.stock_value, currency),
      "Mistari isiyo na gharama: " + Number(summary.uncosted_stock_lines || 0),
      "Bidhaa zenye margin ndogo/sifuri/hasi: " + Number(summary.low_or_negative_margin_lines || 0),
      "",
      "BIDHAA NA VARIANTS"
    ];
    for (const row of items.slice(0, 12)) {
      const name = String(row.product || "Bidhaa") + (row.variant ? " / " + row.variant : "");
      const cost = row.weighted_landed_unit_cost == null ? "Gharama haijulikani" : money(row.weighted_landed_unit_cost, currency) + "/unit";
      const margin = row.expected_unit_margin == null ? "Margin: haijulikani" :
        "Margin: " + money(row.expected_unit_margin, currency) + (row.expected_margin_percent == null ? "" : " (" + row.expected_margin_percent + "%)");
      lines.push("- " + name + ": stock " + row.on_hand + ", cost " + cost + ", bei " + money(row.selling_price, currency) + ", " + margin);
    }
    if (items.length > 12) lines.push("... na mistari mingine " + (items.length - 12) + ".");
    if (supplierRows.length) {
      lines.push("", "LINGANISHA WASAMBAZAJI");
      for (const row of supplierRows.slice(0, 5)) {
        lines.push("- " + row.supplier + ": " + money(row.average_landed_unit_cost, row.currency) +
          "/unit (" + row.invoice_count + " invoice)");
      }
    }
    lines.push("", "Kumbuka: Margin ni makadirio ya bei ya kuuza pungufu wastani wa gharama ya landed; haijatoa kodi, punguzo, delivery au matumizi ya uendeshaji.");
    return lines.join("\n");
  }

  const isFinanceOwner = String(operator.operator_role || "").toLowerCase() === "owner";
  if (/^(FEDHA|FINANCE)$/i.test(message)) {
    if (!isFinanceOwner) return "Muhtasari wa fedha unapatikana kwa mmiliki wa duka pekee.";
    const snapshotResult = await admin.rpc("whatsapp_finance_workspace", { p_sender_hash: senderHash });
    if (snapshotResult.error) {
      if ((snapshotResult.error.message || "").includes("owner WhatsApp connection")) return "Unganisha kwanza namba yako ya WhatsApp kama mmiliki wa duka.";
      throw new Error("whatsapp_finance_workspace_failed");
    }
    const snapshot = snapshotResult.data || {};
    const expenses = Array.isArray(snapshot.expenses) ? snapshot.expenses : [];
    const payroll = Array.isArray(snapshot.payroll_runs) ? snapshot.payroll_runs : [];
    const taxes = Array.isArray(snapshot.tax_profiles) ? snapshot.tax_profiles : [];
    const employees = Array.isArray(snapshot.employees) ? snapshot.employees : [];
    return [
      "MUHTASARI WA FEDHA · " + String(operator.shop_name).toUpperCase(),
      "Matumizi yaliyorekodiwa: " + expenses.length,
      "Mizunguko ya mishahara: " + payroll.length,
      "Mipangilio hai ya kodi: " + taxes.length,
      "Wafanyakazi: " + employees.length,
      expenses.length ? "MATUMIZI YA KARIBUNI\n" + expenses.slice(0,5).map((e:any) =>
        e.reference + " · " + Number(e.amount).toLocaleString("en-US") + " " + e.currency + " · " + e.description
      ).join("\n") : "Bado hakuna matumizi yaliyorekodiwa.",
      "Tuma RIPOTI FEDHA kuona kipindi cha siku 30 zilizopita.",
      "Kurekodi: MATUMIZI 15000 | Umeme wa duka"
    ].join("\n");
  }

  if (/^(RIPOTI\s+FEDHA|FINANCE\s+REPORT)$/i.test(message)) {
    if (!isFinanceOwner) return "Ripoti ya fedha inapatikana kwa mmiliki wa duka pekee.";
    const today = new Date(Date.now() + 3 * 60 * 60 * 1000).toISOString().slice(0,10);
    const from = new Date(Date.now() + 3 * 60 * 60 * 1000 - 29 * 24 * 60 * 60 * 1000).toISOString().slice(0,10);
    const reportResult = await admin.rpc("whatsapp_finance_report", {
      p_sender_hash: senderHash, p_from: from, p_to: today,
    });
    if (reportResult.error) throw new Error("whatsapp_finance_report_failed");
    const rows = Array.isArray(reportResult.data?.by_currency) ? reportResult.data.by_currency : [];
    return rows.length
      ? "RIPOTI YA FEDHA · SIKU 30\n" + rows.map((r:any) =>
          r.currency + "\nMatumizi: " + Number(r.expenses || 0).toLocaleString("en-US") +
          "\nMishahara halisi: " + Number(r.payroll_net || 0).toLocaleString("en-US") +
          "\nJumla debit: " + Number(r.journal_debits || 0).toLocaleString("en-US") +
          "\nJumla credit: " + Number(r.journal_credits || 0).toLocaleString("en-US")
        ).join("\n\n")
      : "Hakuna miamala ya fedha katika kipindi cha siku 30 zilizopita.";
  }

  const expenseMatch = message.match(/^(?:MATUMIZI|EXPENSE)\s+([0-9]{1,14}(?:\.[0-9]{1,2})?)\s*\|\s*(.{3,240})$/i);
  if (expenseMatch) {
    if (!isFinanceOwner) return "Kurekodi matumizi kunaruhusiwa kwa mmiliki wa duka pekee.";
    const amount = Number(expenseMatch[1]);
    const description = cleanText(expenseMatch[2]);
    if (!Number.isFinite(amount) || amount <= 0 || !description) return "Kiasi au maelezo si sahihi. Mfano: MATUMIZI 15000 | Umeme wa duka";
    const requestId = await whatsappMessageRequestId(senderHash,idempotencyKey,"finance-expense-record");
    const reference = "WH-" + requestId.slice(0,8).toUpperCase();
    const expenseResult = await admin.rpc("whatsapp_finance_record_expense", {
      p_sender_hash: senderHash,
      p_request_id: requestId,
      p_expense_reference: reference,
      p_amount: amount,
      p_description: description,
      p_expense_date: new Date(Date.now() + 3 * 60 * 60 * 1000).toISOString().slice(0,10),
      p_currency: currency,
      p_category_id: null,
      p_payee: null,
      p_payment_method: "unspecified",
      p_payment_reference: null,
    });
    if (expenseResult.error) {
      console.error("WhatsApp finance expense record failed:", expenseResult.error.message);
      return "Matumizi hayakuhifadhiwa. Hakiki kiasi na maelezo kisha jaribu tena.";
    }
    if (expenseResult.data?.duplicate) return "Matumizi haya tayari yalirekodiwa. Rejea: " + reference;
    return "MATUMIZI YAMEHIFADHIWA ✓\nRejea: " + reference +
      "\nKiasi: " + amount.toLocaleString("en-US") + " " + currency +
      "\nMaelezo: " + description +
      "\nHali: Yameandikwa kwenye journal ya fedha.";
  }

  if (/^KAMPENI\s+ANZA\s+/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kuandaa kampeni kunaruhusiwa kwa mmiliki au meneja pekee.";
    const parts = message.replace(/^KAMPENI\s+ANZA\s+/i,"").split("|").map((part:string)=>part.trim());
    if (parts.length !== 2 || parts[0].length < 2 || parts[1].length < 2) {
      return "Tumia: KAMPENI ANZA jina | ujumbe wa tangazo (herufi 2–900). Hii huhifadhi draft tu; haitumi ujumbe.";
    }
    const created = await admin.rpc("whatsapp_create_marketing_campaign", {
      p_shop_id: operator.shop_id, p_sender_hash: senderHash, p_name: parts[0], p_body: parts[1],
    });
    if (created.error) return "Kampeni haijahifadhiwa. Hakiki jina na ujumbe (kiwango cha juu herufi 900).";
    return "DRAFT YA KAMPENI IMEHIFADHIWA ✓\nRejea: " + created.data.reference +
      "\nJina: " + parts[0] + "\nWateja walioruhusu matangazo kwa sasa: " + created.data.audience_count +
      "\nHali: DRAFT. Kutuma kampeni bado kunasubiri template iliyoidhinishwa na Meta.";
  }

  if (/^KAMPENI(?:\s+ORODHA)?$/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Orodha ya kampeni inapatikana kwa mmiliki au meneja pekee.";
    const listed = await admin.rpc("whatsapp_list_marketing_campaigns", { p_shop_id: operator.shop_id });
    if (listed.error) throw new Error("marketing_campaign_list_failed");
    const rows = Array.isArray(listed.data) ? listed.data : [];
    return rows.length
      ? "KAMPENI ZA DUKA\n" + rows.map((row:any) => row.reference + " · " + row.name + " · " + row.status.toUpperCase() + " · hadhira: " + row.audience_count).join("\\n")
      : "Bado hakuna kampeni. Tumia KAMPENI ANZA jina | ujumbe.";
  }

  if (/^UJUMBE$/i.test(message)) {
    const summary = await admin.rpc("whatsapp_manager_notification_summary", { p_sender_hash: senderHash });
    if (summary.error) {
      if ((summary.error.message || "").includes("Permission denied")) return "Hali ya taarifa za wateja inapatikana kwa mmiliki au meneja pekee.";
      throw new Error("whatsapp_notification_summary_failed");
    }
    const totals = summary.data?.totals || {};
    const connections = summary.data?.template_connections || {};
    const errors = Array.isArray(summary.data?.failure_codes) ? summary.data.failure_codes : [];
    const count = (key:string) => Number(totals[key] || 0);
    const lines = [
      "TAARIFA ZA UJUMBE · DUKA",
      "Zinazosubiri: " + count("queued"),
      "Zilizotumwa ndani ya saa 24: " + count("sent_last_24h"),
      "Zilizoshindwa ndani ya saa 24: " + count("failed_last_24h"),
      "Zilizozuiwa kwa kutokuwa na ruhusa: " + count("suppressed_total"),
      "Zinazohitaji ukaguzi wa mkono: " + count("ambiguous_send_review"),
      "Claims zilizokwama: " + count("stale_claims"),
      "WABA hai zenye template iliyoidhinishwa: " + Number(connections.active_with_approved_template || 0),
      "WABA hai zinazokosa template iliyoidhinishwa: " + Number(connections.active_missing_approved_template || 0),
    ];
    if (errors.length) lines.push("Sababu kuu za hitilafu: " + errors.slice(0,3).map((item:any)=>String(item.code)+" ("+Number(item.count||0)+")").join(", "));
    lines.push("Kumbuka: ujumbe unaohitaji ukaguzi hautatumwa tena moja kwa moja.");
    return lines.join("\n");
  }

  if (/^MAKUNDI$/i.test(message)) {
    const listed = await admin.rpc("whatsapp_manager_categories", { p_sender_hash: senderHash });
    if (listed.error) throw new Error("whatsapp_category_list_failed");
    const rows = Array.isArray(listed.data) ? listed.data : [];
    if (!rows.length) return "Bado hujaweka makundi. Tuma ONGEZA KUNDI Jina la kundi kuanza.";
    return "MAKUNDI YA DUKA\n" + rows.map((row: any,index: number) =>
      String(index+1) + ". " + row.category_name + " — " + row.product_count + " bidhaa"
    ).join("\n");
  }

  const createCategoryMatch = message.match(/^ONGEZA\s+KUNDI\s+(.{2,60})$/i);
  if (createCategoryMatch) {
    const created = await admin.rpc("whatsapp_manager_create_category", {
      p_sender_hash:senderHash,p_name:createCategoryMatch[1].trim(),p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"category-create"),
    });
    if (created.error) {
      if ((created.error.message || "").includes("Permission denied")) return "Mmiliki au meneja pekee ndiye anayeweza kuongeza kundi.";
      return "Jina la kundi halijakubaliwa. Tumia herufi 2 hadi 60.";
    }
    if (created.data?.reason === "category_exists") return "Kundi hilo tayari lipo: " + created.data.category_name;
    return "Kundi limeongezwa: " + created.data.category_name + ". Sasa unaweza kuweka bidhaa ndani yake.";
  }

  const assignCategoryMatch = message.match(/^WEKA\s+KUNDI\s+(.{1,150}?)\s*\|\s*(.{2,60})$/i);
  if (assignCategoryMatch) {
    const code = randomNumericCode(8);
    const prepared = await admin.rpc("whatsapp_manager_prepare_product_category", {
      p_sender_hash:senderHash,p_product_name:assignCategoryMatch[1].trim(),
      p_category_name:assignCategoryMatch[2].trim(),p_confirmation_hash:await sha256(code),
    });
    if (prepared.error) {
      const detail = prepared.error.message || "";
      if (detail.includes("Product not found")) return "Sijapata bidhaa hiyo kwenye duka lako.";
      if (detail.includes("Category not found")) return "Sijapata kundi hilo. Tuma MAKUNDI au ONGEZA KUNDI jina.";
      if (detail.includes("Permission denied")) return "Huna ruhusa ya kubadili kundi la bidhaa.";
      return "Taarifa za bidhaa au kundi si sahihi.";
    }
    if (prepared.data?.unchanged) return "Bidhaa hiyo tayari ipo kwenye kundi hilo.";
    return "THIBITISHA KUNDI LA BIDHAA\nBidhaa: " + prepared.data.product_name +
      "\nKundi jipya: " + prepared.data.category_name +
      "\nTuma THIBITISHA " + code + " kutekeleza ndani ya dakika 5. Tuma GHAIRI " + code + " kuacha.";
  }

  const availabilityMatch = message.match(/^(FICHA|WEKA)\s+BIDHAA\s+(.{1,150})$/i);
  if (availabilityMatch) {
    const available = availabilityMatch[1].toUpperCase() === "WEKA";
    const code = randomNumericCode(8);
    const prepared = await admin.rpc("whatsapp_manager_prepare_product_availability", {
      p_sender_hash:senderHash,p_product_name:availabilityMatch[2].trim(),
      p_new_available:available,p_confirmation_hash:await sha256(code),
    });
    if (prepared.error) {
      const detail = prepared.error.message || "";
      if (detail.includes("Product not found")) return "Sijapata bidhaa hiyo kwenye duka lako. Tuma BIDHAA kuona orodha.";
      if (detail.includes("Permission denied")) return "Huna ruhusa ya kubadili upatikanaji wa bidhaa.";
      return "Ombi la kubadili bidhaa halikukubaliwa. Hakiki jina la bidhaa.";
    }
    if (prepared.data?.unchanged) return available
      ? "Bidhaa hiyo tayari inapatikana."
      : "Bidhaa hiyo tayari haionekani kwa wateja.";
    return [
      "THIBITISHA UPATIKANAJI WA BIDHAA",
      "Bidhaa: " + prepared.data.product_name,
      "Hali mpya: " + (available ? "INAPATIKANA" : "HAIPATIKANI / IMEFICHWA"),
      "",
      "Tuma THIBITISHA " + code + " kutekeleza.",
      "Msimbo unaisha ndani ya dakika 5. Tuma GHAIRI " + code + " kuacha.",
    ].join("\n");
  }

  if (/^(DUKA|DUKA LANGU|SHOP)$/i.test(message)) {
    const profile = await admin.rpc("whatsapp_manager_shop_profile", { p_sender_hash: senderHash });
    if (profile.error) throw new Error("whatsapp_shop_profile_read_failed");
    const shop = profile.data || {};
    return [
      "TAARIFA ZA DUKA",
      "Jina: " + shop.shop_name,
      "Maelezo: " + (shop.description || "Hayajawekwa"),
      "WhatsApp: " + shop.phone_whatsapp,
      "Anwani: " + (shop.address || "Haijawekwa"),
      "Sarafu: " + shop.currency,
      "Kiungo: https://kisyatiabdul16-star.github.io/digital-business-setup/store.html?shop=" + shop.slug,
      "",
      "Badili: BADILI DUKA JINA|MAELEZO|ANWANI|SIMU|SARAFU | thamani mpya",
    ].join("\n");
  }

  const shopUpdateMatch = message.match(/^BADILI\s+DUKA\s+(JINA|MAELEZO|ANWANI|SIMU|SARAFU)\s*\|\s*(.{1,1000})$/i);
  if (shopUpdateMatch) {
    const fieldMap: Record<string,string> = {
      JINA:"shop_name",MAELEZO:"description",ANWANI:"address",SIMU:"phone_whatsapp",SARAFU:"currency",
    };
    const field = fieldMap[shopUpdateMatch[1].toUpperCase()];
    const value = shopUpdateMatch[2].trim();
    const code = randomNumericCode(8);
    const prepared = await admin.rpc("whatsapp_manager_prepare_shop_profile", {
      p_sender_hash:senderHash,p_field:field,p_value:value,p_confirmation_hash:await sha256(code),
    });
    if (prepared.error) {
      const detail = prepared.error.message || "";
      if (detail.includes("Permission denied")) return "Huna ruhusa ya kubadili taarifa hizi za duka.";
      if (detail.includes("Unsupported currency")) return "Kwa sasa sarafu zinazopatikana ni TZS na USD.";
      if (detail.includes("Invalid WhatsApp phone")) return "Namba ya WhatsApp si sahihi. Tumia mfano +255712345678.";
      if (detail.includes("Invalid shop name")) return "Jina la duka liwe na herufi 2 hadi 100.";
      if (detail.includes("Description too long")) return "Maelezo ya duka yasizidi herufi 1,000.";
      if (detail.includes("Address too long")) return "Anwani ya duka isizidi herufi 250.";
      return "Taarifa za duka hazijakubaliwa. Hakiki thamani uliyotuma.";
    }
    return [
      "THIBITISHA MABADILIKO YA DUKA",
      "Sehemu: " + shopUpdateMatch[1].toUpperCase(),
      "Zamani: " + (prepared.data.old_value || "Haijawekwa"),
      "Mpya: " + (prepared.data.new_value || "Haijawekwa"),
      "",
      "Tuma THIBITISHA " + code + " kutekeleza.",
      "Msimbo unaisha ndani ya dakika 5. Tuma GHAIRI " + code + " kuacha.",
    ].join("\n");
  }


  if (/^SUPPLIER\s+ONGEZA\s+/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Usajili wa supplier unaruhusiwa kwa mmiliki au meneja pekee.";
    const parts = message.replace(/^SUPPLIER\s+ONGEZA\s+/i,"").split("|").map((part:string)=>part.trim());
    if (parts.length < 1 || parts.length > 3 || parts[0].length < 2) return "Tumia: SUPPLIER ONGEZA jina | simu | maelezo";
    const created = await admin.rpc("whatsapp_create_supplier", {
      p_shop_id:operator.shop_id,p_supplier_name:parts[0],p_contact_phone:parts[1] || null,p_notes:parts[2] || null,
    });
    if (created.error) {
      if ((created.error.message || "").includes("Invalid supplier phone")) return "Namba ya supplier si sahihi.";
      return "Supplier hakuweza kuhifadhiwa. Hakiki jina, simu na maelezo.";
    }
    return "SUPPLIER AMEHIFADHIWA ✓\nJina: "+created.data.supplier_name+"\nSasa unaweza kuandaa PO ya kawaida: PO ANZA supplier | bidhaa | kiasi | gharama; au PO ya variant: PO ANZA VARIANT supplier | bidhaa | variant | kiasi | gharama.";
  }

  if (/^SUPPLIER\s+RIPOTI$/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) {
      return "Ripoti ya utendaji wa suppliers inapatikana kwa mmiliki au meneja pekee.";
    }
    const result = await admin.rpc("whatsapp_supplier_performance_snapshot", {
      p_shop_id: operator.shop_id,
    });
    if (result.error) throw new Error("supplier_performance_snapshot_failed");
    const rows = Array.isArray(result.data?.suppliers) ? result.data.suppliers : [];
    if (!rows.length) {
      return "RIPOTI YA SUPPLIERS\nBado hakuna supplier au historia ya manunuzi ya kutosha. Sajili supplier kwa SUPPLIER ONGEZA jina | simu | maelezo.";
    }
    const formatDays = (value: unknown) => value == null ? "haijapatikana" : Number(value).toFixed(1) + " siku";
    return ["RIPOTI YA UTENDAJI WA SUPPLIERS",
      ...rows.slice(0, 10).map((row: any, index: number) =>
        (index + 1) + ". " + row.supplier +
        "\nPO: " + row.purchase_orders + " · zilizokamilika: " + row.completed_orders + " · wazi: " + row.open_orders +
        "\nBidhaa: " + row.received_units + "/" + row.ordered_units + " · fill rate: " + (row.fill_rate_percent == null ? "haijulikani" : row.fill_rate_percent + "%") +
        "\nMuda hadi kupokea kwanza: " + formatDays(row.average_first_receipt_days) +
        "\nMuda hadi kupokea zote: " + formatDays(row.average_completion_days) +
        "\nUwasilishaji kwa wakati: " + (row.on_time_delivery_rate_percent == null ? "bado hakuna data ya ahadi" : row.on_time_delivery_rate_percent + "%") +
        "\nPO zilizochelewa: " + row.overdue_open_orders +
        "\nBidhaa zilizoharibika: " + row.damaged_units + " · " + (row.damaged_rate_percent == null ? "hakuna ukaguzi" : row.damaged_rate_percent + "%") +
        (row.outstanding_units > 0 ? "\nZinazosubiri: " + row.outstanding_units + " vipande" : "")
      ),
      "Kumbuka: kipimo cha wakati hutumia tarehe ya ahadi uliyohifadhi. Ubora hupima tu bidhaa zilizokaguliwa kupitia PO POKEA KAGUZI."
    ].join("\n\n");
  }

  if (/^SUPPLIER\s+FEDHA$/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Ripoti ya fedha za suppliers inapatikana kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_supplier_finance_snapshot",{p_shop_id:operator.shop_id});
    if(result.error) throw new Error("supplier_finance_snapshot_failed");
    const rows=Array.isArray(result.data?.invoices)?result.data.invoices:[];
    const totals=Array.isArray(result.data?.totals_by_currency)?result.data.totals_by_currency:[];
    if(!rows.length) return "FEDHA ZA SUPPLIERS\nBado hakuna ankara zilizosajiliwa. Sajili kwa PO ANKARA PO-REF | namba ya ankara | kiasi | YYYY-MM-DD | YYYY-MM-DD au -.";
    const money=(n:any,c:string)=>Number(n||0).toLocaleString("en-US",{maximumFractionDigits:2})+" "+c;
    return ["FEDHA ZA SUPPLIERS",
      "Ankara: "+result.data.invoice_count,
      ...totals.map((t:any)=>t.currency+": ankara "+money(t.invoiced,t.currency)+" · zimelipwa "+money(t.paid,t.currency)+
        " · credit "+money(t.credit_notes,t.currency)+" · deni "+money(t.outstanding,t.currency)+
        " · overdue "+money(t.overdue_outstanding,t.currency)),
      ...rows.slice(0,8).map((r:any)=>r.reference+" · "+r.status.toUpperCase()+"\n"+r.supplier+" / PO "+r.purchase_order+
        "\nAnkara "+r.invoice_number+": "+money(r.amount,r.currency)+"\nPaid: "+money(r.paid,r.currency)+
        " · Credit: "+money(r.credit_notes,r.currency)+" · Baki: "+money(r.outstanding,r.currency)+"\nDue: "+(r.due_date||"haijawekwa")),
      "Kumbuka: fedha zimejumlishwa kwa kila currency tofauti. Malipo hapa ni rekodi ya meneja, si uthibitisho wa benki au mobile money."
    ].join("\n\n");
  }

  const invoiceMatch=message.match(/^PO\s+ANKARA\s+([A-Z0-9-]{3,40})\s*\|\s*(.{1,100}?)\s*\|\s*([0-9]{1,14}(?:\.[0-9]{1,2})?)\s*\|\s*(\d{4}-\d{2}-\d{2})\s*\|\s*(\d{4}-\d{2}-\d{2}|-)$/i);
  if(invoiceMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kusajili ankara ya supplier kunaruhusiwa kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_register_supplier_invoice",{
      p_shop_id:operator.shop_id,p_order_reference:invoiceMatch[1].toUpperCase(),
      p_supplier_invoice_number:invoiceMatch[2].trim(),p_amount:Number(invoiceMatch[3]),
      p_invoice_date:invoiceMatch[4],p_due_date:invoiceMatch[5]==="-"?null:invoiceMatch[5],
      p_note:null,p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"supplier-invoice-register"),p_actor_user_id:operator.user_id||null,
    });
    if(result.error) return "Ankara haijasajiliwa. Hakiki PO imeshatumwa, namba ya invoice haijatumika na tarehe ni sahihi.";
    return "ANKARA YA SUPPLIER IMEHIFADHIWA ✓\nRejea: "+result.data.reference+"\nNamba ya supplier: "+result.data.supplier_invoice_number+
      "\nKiasi: "+result.data.amount+" "+result.data.currency+"\nDue date: "+(result.data.due_date||"haijawekwa")+"\nSasa unaweza kurekodi awamu kwa PO LIPA "+result.data.reference+" | kiasi | njia | reference | maelezo.";
  }

  const paymentMatch=message.match(/^PO\s+LIPA\s+(SI-[A-Z0-9]{8})\s*\|\s*([0-9]{1,14}(?:\.[0-9]{1,2})?)\s*\|\s*(cash|bank_transfer|mobile_money|cheque|other)\s*\|\s*(.{1,120}?)\s*\|\s*(.{3,500})$/i);
  if(paymentMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kurekodi malipo ya supplier kunaruhusiwa kwa mmiliki au meneja pekee.";
    const method=paymentMatch[3].toLowerCase(),reference=paymentMatch[4].trim()==="-"?null:paymentMatch[4].trim();
    const result=await admin.rpc("whatsapp_record_supplier_invoice_payment",{
      p_shop_id:operator.shop_id,p_invoice_reference:paymentMatch[1].toUpperCase(),
      p_amount:Number(paymentMatch[2]),p_payment_method:method,p_payment_reference:reference,
      p_note:paymentMatch[5].trim(),p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"supplier-invoice-payment"),p_actor_user_id:operator.user_id||null,
    });
    if(result.error) return "Malipo hayakurekodiwa. Hakiki deni lililobaki, invoice reference na payment reference. Mfumo hauwezi kurekodi kiasi kinachozidi deni.";
    return "REKODI YA MALIPO IMEHIFADHIWA ✓\nInvoice: "+result.data.invoice_reference+"\nImerekodiwa: "+result.data.payment_recorded+" "+result.data.currency+
      "\nJumla iliyolipwa: "+result.data.paid_total+"\nCredit notes: "+result.data.credit_notes_total+"\nDeni lililobaki: "+result.data.outstanding+
      "\nHii ni rekodi ya malipo uliyoeleza; haijaanzisha wala kuthibitisha muamala wa benki/mobile money.";
  }

  const creditMatch=message.match(/^PO\s+CREDIT\s+(SI-[A-Z0-9]{8})\s*\|\s*(SC-[A-Z0-9]{8})\s*\|\s*(.{1,100}?)\s*\|\s*([0-9]{1,14}(?:\.[0-9]{1,2})?)\s*\|\s*(.{3,500})$/i);
  if(creditMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kurekodi supplier credit note kunaruhusiwa kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_apply_supplier_credit_note",{
      p_shop_id:operator.shop_id,p_invoice_reference:creditMatch[1].toUpperCase(),
      p_claim_reference:creditMatch[2].toUpperCase(),p_credit_note_number:creditMatch[3].trim(),
      p_amount:Number(creditMatch[4]),p_note:creditMatch[5].trim(),
      p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"supplier-credit-note"),p_actor_user_id:operator.user_id||null,
    });
    if(result.error) return "Credit note haijahifadhiwa. Hakiki supplier, PO, dai lililokubaliwa kwa credit_note na kiasi kisichozidi thamani ya dai au deni.";
    return "SUPPLIER CREDIT NOTE IMEHIFADHIWA ✓\nNamba: "+result.data.credit_note_number+"\nDai: "+result.data.claim_reference+
      "\nInvoice: "+result.data.invoice_reference+"\nCredit: "+result.data.amount+" "+result.data.currency+
      "\nDeni jipya: "+result.data.outstanding_after+" "+result.data.currency+"\nDai limewekwa SETTLED kwa sababu credit note imerekodiwa.";
  }

  if (/^SUPPLIERS$/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Orodha ya suppliers inapatikana kwa mmiliki au meneja pekee.";
    const snapshot=await admin.rpc("whatsapp_purchase_order_snapshot",{p_shop_id:operator.shop_id});
    if(snapshot.error) throw new Error("supplier_snapshot_failed");
    const suppliers=Array.isArray(snapshot.data?.suppliers)?snapshot.data.suppliers:[];
    return suppliers.length ? "SUPPLIERS WA DUKA\n"+suppliers.map((s:any,i:number)=>(i+1)+". "+s.name+(s.phone?" — "+s.phone:"")).join("\n") : "Bado hujasajili supplier. Tuma: SUPPLIER ONGEZA jina | simu | maelezo";
  }


  const branchAccessMatch=message.match(/^BRANCH\s+(RUHUSA|ONDOA)\s+([0-9+()\s-]{8,24})\s*\|\s*(.{2,100})$/i);
  if(branchAccessMatch) {
    if(!["owner","manager"].includes(String(operator.operator_role||"").toLowerCase())) return "Kutoa au kuondoa ruhusa ya tawi kunaruhusiwa kwa mmiliki au meneja pekee.";
    const targetPhone=branchAccessMatch[2].replace(/\D/g,"");
    if(!/^[0-9]{8,15}$/.test(targetPhone) || !senderHashSecret) return "Namba ya WhatsApp si sahihi. Tumia namba ya kimataifa, mfano 2557XXXXXXXX.";
    const targetHash=await hmac(senderHashSecret,targetPhone);
    const grant=branchAccessMatch[1].toUpperCase()==="RUHUSA";
    const result=await admin.rpc("whatsapp_set_branch_operator_access",{
      p_shop_id:operator.shop_id,p_target_sender_hash:targetHash,p_location_name:branchAccessMatch[3].trim(),
      p_grant:grant,p_actor_sender_hash:senderHash,
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("Target operator is not active")) return "Namba hiyo haijaunganishwa kama mtumishi hai wa duka hili.";
      if(detail.includes("only for staff")) return "Ruhusa ya eneo inaweza kupewa akaunti ya staff pekee.";
      if(detail.includes("branch or warehouse")) return "Tawi/ghala hilo halipo au halijawashwa. Angalia LOCATIONS.";
      return "Ruhusa ya tawi haikubadilishwa. Hakiki namba na eneo.";
    }
    return (grant?"RUHUSA YA TAWI IMETOLEWA ✓":"RUHUSA YA TAWI IMEONDOLEWA ✓")+"\nMtumishi: "+targetPhone+"\nEneo: "+result.data.location;
  }

  const branchCreateMatch=message.match(/^OMBI\s+ANZA\s+(.{2,100}?)\s*\|\s*(.{3,500})$/i);
  if(branchCreateMatch) {
    const branchRequestId=await whatsappMessageRequestId(senderHash,idempotencyKey,"branch-purchase-create");
    const result=await admin.rpc("whatsapp_create_branch_purchase_request",{
      p_shop_id:operator.shop_id,p_location_name:branchCreateMatch[1].trim(),
      p_currency:String(operator.currency||currency||"TZS").toUpperCase(),
      p_reason:branchCreateMatch[2].trim(),p_sender_hash:senderHash,
      p_request_id:branchRequestId,
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("not assigned")) return "Huna ruhusa ya kuanzisha ombi kwa tawi hilo. Meneja akupe ruhusa kwanza.";
      if(detail.includes("branch or warehouse")) return "Tawi/g hala halijapatikana. Tumia LOCATIONS kuona maeneo yaliyopo.";
      return "Ombi halikuanzishwa. Hakiki jina la tawi na sababu.";
    }
    return "OMBI LA TAWI LIMEANZISHWA ✓\nRejea: "+result.data.reference+"\nEneo: "+result.data.location+
      "\nSasa ongeza bidhaa: OMBI BIDHAA "+result.data.reference+" | bidhaa | kiasi | gharama ya kipande.";
  }

  const branchItemMatch=message.match(/^OMBI\s+BIDHAA\s+([A-Z0-9-]{3,40})\s*\|\s*(.{2,160}?)\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,12}(?:\.[0-9]{1,2})?)$/i);
  if(branchItemMatch) {
    const branchItemRequestId=await whatsappMessageRequestId(senderHash,idempotencyKey,"branch-purchase-item:"+branchItemMatch[1].toUpperCase());
    const result=await admin.rpc("whatsapp_add_branch_purchase_request_item",{
      p_shop_id:operator.shop_id,p_request_reference:branchItemMatch[1].toUpperCase(),
      p_product_name:branchItemMatch[2].trim(),p_quantity:Number(branchItemMatch[3]),
      p_estimated_unit_cost:Number(branchItemMatch[4]),p_sender_hash:senderHash,
      p_request_id:branchItemRequestId,
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("Product not found")) return "Bidhaa haipo au haipatikani kwenye katalogi ya duka.";
      if(detail.includes("not assigned")) return "Huna ruhusa ya tawi hili.";
      if(detail.includes("Only draft")) return "Ombi hili si draft tena; haliwezi kuhaririwa.";
      if(detail.includes("duplicate key")) return "Bidhaa hii tayari ipo kwenye ombi. Tumia ombi jipya kwa sasa.";
      return "Bidhaa haikuongezwa. Hakiki rejea, kiasi na gharama.";
    }
    return "BIDHAA IMEONGEZWA KWENYE OMBI ✓\n"+result.data.product+" × "+result.data.quantity+
      "\nMakadirio: "+Number(result.data.estimated_total).toLocaleString("en-US")+" "+result.data.currency+
      "\nOngeza bidhaa nyingine au tuma: OMBI TUMA "+result.data.reference;
  }

  const branchSubmitMatch=message.match(/^OMBI\s+TUMA\s+([A-Z0-9-]{3,40})$/i);
  if(branchSubmitMatch) {
    const result=await admin.rpc("whatsapp_submit_branch_purchase_request",{
      p_shop_id:operator.shop_id,p_request_reference:branchSubmitMatch[1].toUpperCase(),p_sender_hash:senderHash,
    });
    if(result.error) return "Ombi halikutumwa. Hakikisha lina bidhaa na bado ni draft.";
    return "OMBI LIMETUMWA KWA IDHINI ✓\nRejea: "+result.data.reference+"\nMakadirio: "+
      Number(result.data.estimated_total).toLocaleString("en-US")+" "+result.data.currency+
      "\nMakao makuu yatahakiki kabla ya kuunda PO.";
  }

  if(/^OMBI\s+ORODHA$/i.test(message)) {
    const result=await admin.rpc("whatsapp_branch_purchase_request_snapshot",{p_shop_id:operator.shop_id,p_sender_hash:senderHash});
    if(result.error) return "Orodha ya maombi haipatikani kwa sasa.";
    const requests=Array.isArray(result.data?.requests)?result.data.requests:[];
    const demand=Array.isArray(result.data?.aggregated_demand)?result.data.aggregated_demand:[];
    const assignments=Array.isArray(result.data?.assignments)?result.data.assignments:[];
    return ["MAOMBI YA MANUNUZI YA MATAWI","Yanayosubiri idhini: "+Number(result.data?.pending_count||0),
      ...(requests.length?requests.slice(0,10).map((r:any)=>r.reference+" · "+r.location+" · "+r.status.toUpperCase()+
        "\n"+Number(r.estimated_total).toLocaleString("en-US")+" "+r.currency+" · "+r.items.length+" bidhaa"):["Hakuna ombi lililo wazi."]),
      ...(demand.length?["\nMAHITAJI YALIYOKUSANYWA",...demand.slice(0,10).map((d:any)=>d.product+": "+d.requested_units+
        " vipande · "+Number(d.estimated_value).toLocaleString("en-US")+" "+d.currency+
        "\n"+(Array.isArray(d.locations)?d.locations.map((l:any)=>l.location+" gap "+l.net_gap).join(" · "):""))]:[]),
      ...(assignments.length?["\nRUHUSA ZA MATAWI",...assignments.slice(0,10).map((a:any)=>a.staff_name+" → "+a.location)]:[])
    ].join("\n");
  }

  const variantListMatch=message.match(/^VARIANT\s+ORODHA\s+(.{1,150})$/i);
  if(variantListMatch) {
    const result=await admin.rpc("whatsapp_manager_variant_list",{
      p_sender_hash:senderHash,p_product_name:variantListMatch[1].trim(),
    });
    if(result.error) return "Orodha ya variant haipatikani: "+(result.error.message||"hakiki jina la bidhaa na ruhusa.").slice(0,220);
    const variants=Array.isArray(result.data?.variants)?result.data.variants:[];
    if(!variants.length) return "Bidhaa "+result.data.product_name+" haina variant bado. Tumia VARIANT ONGEZA.";
    return ["VARIANT ZA "+result.data.product_name,...variants.map((v:any)=>
      (v.is_active?"✓ ":"⏸ ")+v.name+
      (v.attributes&&Object.keys(v.attributes).length?" · "+Object.entries(v.attributes).map(([k,val])=>k+"="+val).join(", "):"")+
      (v.sku?" · SKU "+v.sku:"")+
      (v.price_override?" · Bei "+money(v.price_override):"")+
      (v.is_active?"":" · ZIMEZIMWA"))].join("\n");
  }
  const variantAddMatch=message.match(/^VARIANT\s+ONGEZA\s+(.{1,150}?)\s*\|\s*(.{1,120}?)\s*\|\s*(.{0,200}?)\s*\|\s*(.{0,80}?)\s*\|\s*([0-9]{1,12}(?:\.[0-9]{1,2})?)$/i);
  if(variantAddMatch) {
    let attributes:Record<string,string>;
    try { attributes=parseVariantAttributes(variantAddMatch[3]); }
    catch(error) { return String(error instanceof Error?error.message:"Sifa za variant si sahihi."); }
    const result=await admin.rpc("whatsapp_manager_variant_save",{
      p_sender_hash:senderHash,p_product_name:variantAddMatch[1].trim(),p_existing_variant_name:null,
      p_variant_name:variantAddMatch[2].trim(),p_attributes:attributes,
      p_sku:variantAddMatch[4].trim()||null,p_price_override:Number(variantAddMatch[5]),
    });
    if(result.error) return "Variant haikuongezwa: "+(result.error.message||"hakiki bidhaa, jina na bei.").slice(0,220);
    await triggerCatalogSync(operator.shop_id);
    return "VARIANT IMEONGEZWA ✓\nBidhaa: "+result.data.product_name+"\nChaguo: "+result.data.variant_name+
      "\nUsawazishaji wa katalogi umeanzishwa.";
  }
  const variantEditMatch=message.match(/^VARIANT\s+BADILI\s+(.{1,150}?)\s*\|\s*(.{1,120}?)\s*\|\s*(.{1,120}?)\s*\|\s*(.{0,200}?)\s*\|\s*(.{0,80}?)\s*\|\s*([0-9]{1,12}(?:\.[0-9]{1,2})?)$/i);
  if(variantEditMatch) {
    let attributes:Record<string,string>;
    try { attributes=parseVariantAttributes(variantEditMatch[4]); }
    catch(error) { return String(error instanceof Error?error.message:"Sifa za variant si sahihi."); }
    const result=await admin.rpc("whatsapp_manager_variant_save",{
      p_sender_hash:senderHash,p_product_name:variantEditMatch[1].trim(),
      p_existing_variant_name:variantEditMatch[2].trim(),p_variant_name:variantEditMatch[3].trim(),
      p_attributes:attributes,p_sku:variantEditMatch[5].trim()||null,p_price_override:Number(variantEditMatch[6]),
    });
    if(result.error) return "Variant haikubadilishwa: "+(result.error.message||"hakiki taarifa na ruhusa.").slice(0,220);
    await triggerCatalogSync(operator.shop_id);
    return "VARIANT IMEBADILISHWA ✓\n"+result.data.product_name+" · "+result.data.variant_name+
      "\nUsawazishaji wa katalogi umeanzishwa.";
  }
  const variantDisableMatch=message.match(/^VARIANT\s+(ZIMA|WASHA)\s+(.{1,150}?)\s*\|\s*(.{1,120})$/i);
  if(variantDisableMatch) {
    const activate=variantDisableMatch[1].toUpperCase()==="WASHA";
    const result=await admin.rpc("whatsapp_manager_variant_set_active",{
      p_sender_hash:senderHash,p_product_name:variantDisableMatch[2].trim(),
      p_variant_name:variantDisableMatch[3].trim(),p_is_active:activate,
    });
    if(result.error) return "Hali ya variant haikubadilishwa: "+(result.error.message||"hakiki bidhaa, variant na ruhusa.").slice(0,220);
    await triggerCatalogSync(operator.shop_id);
    return "VARIANT "+(activate?"IMEWASHWA":"IMEZIMWA")+" ✓\n"+result.data.product_name+
      " · "+result.data.variant_name+"\nUsawazishaji wa katalogi umeanzishwa.";
  }

  const variantTransferCreateMatch=message.match(/^UGAVI\s+ANZA\s+VARIANT\s+(.{2,120}?)\s*\|\s*(.{2,120}?)\s*\|\s*(.{1,150}?)\s*\|\s*(.{1,150}?)\s*\|\s*([0-9]{1,10})(?:\s*\|\s*(.{0,500}))?$/i);
  if(variantTransferCreateMatch) {
    const transferRequestId=await whatsappMessageRequestId(senderHash,idempotencyKey,"variant-stock-transfer-create");
    const result=await admin.rpc("whatsapp_create_variant_stock_transfer",{
      p_shop_id:operator.shop_id,p_source_location:variantTransferCreateMatch[1].trim(),
      p_destination_location:variantTransferCreateMatch[2].trim(),p_product_name:variantTransferCreateMatch[3].trim(),
      p_variant_name:variantTransferCreateMatch[4].trim(),p_quantity:Number(variantTransferCreateMatch[5]),
      p_sender_hash:senderHash,p_request_id:transferRequestId,
      p_note:(variantTransferCreateMatch[6]||"").trim()||null,
    });
    if(result.error) return "Uhamisho wa variant haukuanzishwa: "+(result.error.message||"hakiki eneo, bidhaa, variant na stock.").slice(0,250);
    return "OMBI LA UHAMISHO WA VARIANT LIMEUNDWA ✓\nRejea: "+result.data.reference+
      "\nBidhaa: "+result.data.product+" · "+result.data.variant+" · "+result.data.quantity+
      "\nHali: REQUESTED\nBaada ya kukagua, mmiliki/meneja atume UGAVI TUMA VARIANT "+result.data.reference;
  }
  const variantTransferDispatchMatch=message.match(/^UGAVI\s+TUMA\s+VARIANT\s+(TR-[A-Z0-9]{8,12})$/i);
  if(variantTransferDispatchMatch) {
    const result=await admin.rpc("whatsapp_dispatch_variant_stock_transfer",{
      p_shop_id:operator.shop_id,p_transfer_reference:variantTransferDispatchMatch[1].toUpperCase(),p_sender_hash:senderHash,
    });
    if(result.error) return "Uhamisho wa variant haujatolewa: "+(result.error.message||"hakiki ruhusa na stock.").slice(0,250);
    return "VARIANT IMETOKA GHALA LA CHANZO ✓\nRejea: "+result.data.reference+
      "\nVariant: "+result.data.variant+" · "+result.data.quantity+
      "\nTawi lengwa lipokee kwa UGAVI POKEA VARIANT "+result.data.reference+" | nzuri | imeharibika | imepotea";
  }
  const variantTransferReceiveMatch=message.match(/^UGAVI\s+POKEA\s+VARIANT\s+(TR-[A-Z0-9]{8,12})\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,10})(?:\s*\|\s*(.{0,500}))?$/i);
  if(variantTransferReceiveMatch) {
    const receiptRequestId=await whatsappMessageRequestId(senderHash,idempotencyKey,"variant-stock-transfer-receive:"+variantTransferReceiveMatch[1].toUpperCase());
    const good=Number(variantTransferReceiveMatch[2]),damaged=Number(variantTransferReceiveMatch[3]),lost=Number(variantTransferReceiveMatch[4]);
    if(good+damaged+lost<=0) return "Weka angalau kiasi kimoja. Mfano: UGAVI POKEA VARIANT TR-REF | 8 | 1 | 1";
    const result=await admin.rpc("whatsapp_receive_variant_stock_transfer",{
      p_shop_id:operator.shop_id,p_transfer_reference:variantTransferReceiveMatch[1].toUpperCase(),
      p_sender_hash:senderHash,p_request_id:receiptRequestId,p_good_units:good,
      p_damaged_units:damaged,p_lost_units:lost,p_note:(variantTransferReceiveMatch[5]||"").trim()||null,
    });
    if(result.error) return "Upokeaji wa variant haujakamilika: "+(result.error.message||"hakiki kiasi, ruhusa na hali ya uhamisho.").slice(0,250);
    return ["UPokeaji WA VARIANT UMEREKODIWA ✓","Rejea: "+result.data.reference,
      "Variant: "+result.data.variant,"Nzuri sasa: "+result.data.good_units_now,
      "Zilizoharibika sasa: "+result.data.damaged_units_now,
      "Zilizopotea sasa: "+result.data.lost_units_now,
      "Bado safarini: "+result.data.remaining_in_transit,"Hali: "+result.data.status.toUpperCase(),
      "Nzuri zimeingia stock; zilizoharibika zimezuiwa; zilizopotea zimeandikwa kwenye ledger."].join("\n");
  }

  const transferCreateMatch=message.match(/^UGAVI\s+ANZA\s+(.{2,120}?)\s*\|\s*(.{2,120}?)\s*\|\s*(.{1,150}?)\s*\|\s*([0-9]{1,10})(?:\s*\|\s*(.{0,500}))?$/i);
  if(transferCreateMatch) {
    const transferRequestId=await whatsappMessageRequestId(senderHash,idempotencyKey,"stock-transfer-create");
    const result=await admin.rpc("whatsapp_create_stock_transfer",{
      p_shop_id:operator.shop_id,p_source_location:transferCreateMatch[1].trim(),
      p_destination_location:transferCreateMatch[2].trim(),p_product_name:transferCreateMatch[3].trim(),
      p_quantity:Number(transferCreateMatch[4]),p_sender_hash:senderHash,
      p_request_id:transferRequestId,p_note:(transferCreateMatch[5]||"").trim()||null,
    });
    if(result.error) return "Uhamisho haukuanzishwa: "+(result.error.message||"hakiki eneo, bidhaa na stock inayopatikana.").slice(0,250);
    return "OMBI LA UHAMISHO LIMEUNDWA\nRejea: "+result.data.reference+"\nBidhaa: "+result.data.product+" · "+result.data.quantity+
      "\nHali: REQUESTED\nMmiliki/meneja atumie UGAVI TUMA "+result.data.reference+" baada ya kukagua.";
  }
  const transferDispatchMatch=message.match(/^UGAVI\s+TUMA\s+(TR-[A-Z0-9]{8,12})$/i);
  if(transferDispatchMatch) {
    const result=await admin.rpc("whatsapp_dispatch_stock_transfer",{
      p_shop_id:operator.shop_id,p_transfer_reference:transferDispatchMatch[1].toUpperCase(),p_sender_hash:senderHash,
    });
    if(result.error) return "Uhamisho haujatolewa: "+(result.error.message||"hakiki ruhusa na stock.").slice(0,250);
    return "STOCK IMETOKA GHALA LA CHANZO\nRejea: "+result.data.reference+"\nHali: DISPATCHED\nTawi lengwa lithibitishe kwa UGAVI POKEA "+result.data.reference;
  }
  const transferReceiveMatch=message.match(/^UGAVI\s+POKEA\s+(TR-[A-Z0-9]{8,12})\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,10})(?:\s*\|\s*(.{0,500}))?$/i);
  if(transferReceiveMatch) {
    const receiptRequestId=await whatsappMessageRequestId(senderHash,idempotencyKey,"stock-transfer-receive:"+transferReceiveMatch[1].toUpperCase());
    const good=Number(transferReceiveMatch[2]),damaged=Number(transferReceiveMatch[3]),lost=Number(transferReceiveMatch[4]);
    if(good+damaged+lost<=0) return "Lazima uweke angalau kiasi kimoja. Mfano: UGAVI POKEA TR-REF | 8 | 1 | 1 | maelezo";
    const result=await admin.rpc("whatsapp_receive_stock_transfer",{
      p_shop_id:operator.shop_id,p_transfer_reference:transferReceiveMatch[1].toUpperCase(),
      p_sender_hash:senderHash,p_request_id:receiptRequestId,p_good_units:good,
      p_damaged_units:damaged,p_lost_units:lost,p_note:(transferReceiveMatch[5]||"").trim()||null,
    });
    if(result.error) return "Upokeaji haujakamilika: "+(result.error.message||"hakiki kiasi kilichobaki, ruhusa na hali ya uhamisho.").slice(0,250);
    return ["UPokeaji WA UGAVI UMEREKODIWA ✓","Rejea: "+result.data.reference,"Bidhaa: "+result.data.product,
      "Nzuri sasa: "+result.data.good_units_now+" · Jumla nzuri: "+result.data.good_units_total,
      "Zilizoharibika sasa: "+result.data.damaged_units_now+" · Jumla: "+result.data.damaged_units_total,
      "Zilizopotea sasa: "+result.data.lost_units_now+" · Jumla: "+result.data.lost_units_total,
      "Bado safarini: "+result.data.remaining_in_transit,"Hali: "+result.data.status.toUpperCase(),
      "Nzuri zimeingia stock; zilizoharibika zimezuiwa; zilizopotea hazijaongezwa stock."].join("\n");
  }

  if(/^OMBI\s+UGAVI$/i.test(message)) {
    const result=await admin.rpc("whatsapp_branch_stock_rebalance_snapshot",{
      p_shop_id:operator.shop_id,p_sender_hash:senderHash,
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("owner or manager")) return "OMBI UGAVI inapatikana kwa mmiliki au meneja pekee.";
      return "Mapendekezo ya ugavi hayapatikani kwa sasa. Hakiki taarifa za stock na maombi ya matawi.";
    }
    const transfers=Array.isArray(result.data?.transfer_recommendations)?result.data.transfer_recommendations:[];
    const products=Array.isArray(result.data?.product_summary)?result.data.product_summary:[];
    return [
      "MAPENDEKEZO YA UGAVI WA MATAWI",
      "Mistari ya uhamisho: "+Number(result.data?.transfer_line_count||0),
      "Jumla ya vipande vinavyoweza kuhamishwa: "+Number(result.data?.total_transfer_units||0),
      ...(transfers.length?["\nHAMISHA STOCK",...transfers.slice(0,12).map((x:any)=>x.product+" · "+x.quantity+" pcs\n"+x.from_location+" → "+x.to_location)]:["Hakuna uhamisho wa ndani unaopendekezwa kwa sasa."]),
      ...(products.length?["\nMAPENGO BAADA YA UGAVI",...products.slice(0,12).map((x:any)=>x.product+": baki "+x.remaining_purchase_gap+" pcs kununua")]:[]),
      "\nHaya ni mapendekezo tu. Hakuna stock iliyohamishwa au PO iliyotengenezwa. Uhamisho halisi tumia workflow ya inventory transfer."
    ].join("\n");
  }

  const branchApproveMatch=message.match(/^OMBI\s+IDHINISHA\s+([A-Z0-9-]{3,40})\s*\|\s*(.{3,500})$/i);
  if(branchApproveMatch) {
    const result=await admin.rpc("whatsapp_approve_branch_purchase_request",{
      p_shop_id:operator.shop_id,p_request_reference:branchApproveMatch[1].toUpperCase(),
      p_sender_hash:senderHash,p_note:branchApproveMatch[2].trim(),
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("Requester cannot")) return "Aliyeanzisha ombi hawezi kujidhinisha mwenyewe.";
      if(detail.includes("requires owner")) return "Ombi lililoanzishwa na meneja linahitaji idhini ya mmiliki.";
      return "Ombi halikuidhinishwa. Hakiki ruhusa na hali ya ombi.";
    }
    return "OMBI LA TAWI LIMEIDHINISHWA ✓\n"+result.data.reference+"\nMakadirio: "+
      Number(result.data.estimated_total).toLocaleString("en-US")+" "+result.data.currency+
      "\nSasa badilisha kuwa PO: OMBI GEUZA "+result.data.reference+" | supplier.";
  }

  const branchRejectMatch=message.match(/^OMBI\s+KATAA\s+([A-Z0-9-]{3,40})\s*\|\s*(.{3,500})$/i);
  if(branchRejectMatch) {
    const result=await admin.rpc("whatsapp_reject_branch_purchase_request",{
      p_shop_id:operator.shop_id,p_request_reference:branchRejectMatch[1].toUpperCase(),
      p_sender_hash:senderHash,p_reason:branchRejectMatch[2].trim(),
    });
    if(result.error) return "Ombi halikukataliwa. Hakiki ruhusa, rejea na sababu.";
    return "OMBI LA TAWI LIMEKATALIWA ✓\n"+result.data.reference+"\nSababu imehifadhiwa kwenye audit.";
  }

  const branchConvertMatch=message.match(/^OMBI\s+GEUZA\s+([A-Z0-9-]{3,40})\s*\|\s*(.{2,120})$/i);
  if(branchConvertMatch) {
    const result=await admin.rpc("whatsapp_convert_branch_request_to_po",{
      p_shop_id:operator.shop_id,p_request_reference:branchConvertMatch[1].toUpperCase(),
      p_supplier_name:branchConvertMatch[2].trim(),p_sender_hash:senderHash,
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("Supplier not found")) return "Supplier huyo hajasajiliwa. Tumia SUPPLIERS au SUPPLIER ONGEZA.";
      if(detail.includes("Requester cannot")) return "Aliyeanzisha ombi hawezi kuligeuza mwenyewe kuwa PO.";
      return "Ombi halikugeuzwa kuwa PO. Hakiki idhini na supplier.";
    }
    return "OMBI LIMEGEUZWA KUWA PO ✓\nOmbi: "+result.data.request_reference+"\nPO: "+result.data.purchase_order_reference+
      "\nSupplier: "+result.data.supplier+"\nMstari wa bidhaa: "+result.data.line_count+
      "\nJumla: "+Number(result.data.estimated_total).toLocaleString("en-US")+" "+result.data.currency+
      "\nPO status: DRAFT · IDHINI INASUBIRI\nTuma PO IDHINI "+result.data.purchase_order_reference+" | sababu ili ianze idhini ya PO.";
  }

  const variantPoCreateMatch=message.match(/^PO\s+ANZA\s+VARIANT\s+(.{2,120}?)\s*\|\s*(.{2,160}?)\s*\|\s*(.{1,120}?)\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,12}(?:\.[0-9]{1,2})?)$/i);
  if(variantPoCreateMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role||"").toLowerCase())) return "Kuandaa PO za variant kunaruhusiwa kwa mmiliki au meneja pekee.";
    const created=await admin.rpc("whatsapp_create_variant_purchase_order_by_name",{
      p_sender_hash:senderHash,p_supplier_name:variantPoCreateMatch[1].trim(),
      p_product_name:variantPoCreateMatch[2].trim(),p_variant_name:variantPoCreateMatch[3].trim(),
      p_quantity:Number(variantPoCreateMatch[4]),p_unit_cost:Number(variantPoCreateMatch[5]),
      p_currency:String(operator.currency||"TZS"),
    });
    if(created.error) {
      const detail=created.error.message||"";
      if(detail.includes("Supplier not found")) return "Supplier huyo hajasajiliwa au amezimwa. Tumia SUPPLIERS au SUPPLIER ONGEZA.";
      if(detail.includes("Product not found")) return "Bidhaa haijapatikana kwenye katalogi ya duka.";
      if(detail.includes("variant not found")) return "Variant haipo au imezimwa. Tumia VARIANT ORODHA bidhaa.";
      if(detail.includes("owner or manager")) return "Mmiliki au meneja mwenye WhatsApp iliyounganishwa pekee ndiye anayeweza kuunda PO.";
      return "Draft ya PO ya variant haikuundwa. Hakiki supplier, bidhaa, variant, kiasi na gharama.";
    }
    const po=created.data;
    return ["DRAFT YA PO YA VARIANT IMETENGENEZWA ✓","Rejea: "+po.order_reference,
      "Supplier: "+po.supplier,"Bidhaa: "+po.product_name,"Variant: "+po.variant_name,
      "Kiasi: "+po.quantity,"Gharama ya kipande: "+po.unit_cost+" "+po.currency,
      "Jumla: "+po.total_cost+" "+po.currency,"Hali: DRAFT · IDHINI INASUBIRI",
      "Tuma PO IDHINI "+po.order_reference+" | sababu ya manunuzi ili ianze approval."].join("\n");
  }

  const addVariantPoLineMatch=message.match(/^PO\s+ONGEZA\s+VARIANT\s+([A-Z0-9-]{3,40})\s*\|\s*(.{2,160}?)\s*\|\s*(.{1,120}?)\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,12}(?:\.[0-9]{1,2})?)$/i);
  if(addVariantPoLineMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role||"").toLowerCase())) return "Kuongeza mstari wa PO kunaruhusiwa kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_add_variant_purchase_order_item",{
      p_sender_hash:senderHash,p_order_reference:addVariantPoLineMatch[1].toUpperCase(),
      p_product_name:addVariantPoLineMatch[2].trim(),p_variant_name:addVariantPoLineMatch[3].trim(),
      p_quantity:Number(addVariantPoLineMatch[4]),p_unit_cost:Number(addVariantPoLineMatch[5]),
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("Variant already exists")) return "Variant hiyo tayari ipo kwenye PO hii. Kila variant iwe na mstari mmoja tu.";
      if(detail.includes("Only unsubmitted draft")) return "PO hii tayari imetumwa au imeombewa idhini. Haiwezi kuongezewa mstari.";
      if(detail.includes("Product not found")) return "Bidhaa haijapatikana kwenye katalogi ya duka.";
      if(detail.includes("variant not found")) return "Variant haipo au imezimwa. Tumia VARIANT ORODHA bidhaa.";
      return "Mstari wa variant haukuongezwa. Hakiki PO, bidhaa, variant, kiasi na gharama.";
    }
    return ["VARIANT IMEONGEZWA KWENYE PO ✓","PO: "+result.data.order_reference,
      "Bidhaa: "+result.data.product_name,"Variant: "+result.data.variant_name,
      "Kiasi: "+result.data.quantity,"Gharama ya kipande: "+result.data.unit_cost+" "+result.data.currency,
      "Jumla ya mstari: "+result.data.line_total+" "+result.data.currency,
      "Mistari yote ya PO: "+result.data.line_count,"Jumla ya PO: "+result.data.estimated_total+" "+result.data.currency,
      "Hali: DRAFT · IDHINI INASUBIRI","Ongeza variants nyingine kisha tuma PO IDHINI "+result.data.order_reference+" | sababu."].join("\n");
  }

  const poCreateMatch=message.match(/^PO\s+ANZA\s+(.{2,120}?)\s*\|\s*(.{2,160}?)\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,12}(?:\.[0-9]{1,2})?)$/i);
  if(poCreateMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kuandaa manunuzi kunaruhusiwa kwa mmiliki au meneja pekee.";
    const created=await admin.rpc("whatsapp_create_purchase_order_by_name",{
      p_shop_id:operator.shop_id,p_supplier_name:poCreateMatch[1].trim(),p_product_name:poCreateMatch[2].trim(),
      p_quantity:Number(poCreateMatch[3]),p_unit_cost:Number(poCreateMatch[4]),p_currency:String(operator.currency || "TZS"),
      p_created_by:operator.user_id || null,
    });
    if(created.error) {
      const detail=created.error.message || "";
      if(detail.includes("Supplier not found")) return "Supplier huyo hajasajiliwa. Tuma SUPPLIERS kuona orodha au sajili kwa SUPPLIER ONGEZA.";
      if(detail.includes("Product not found")) return "Bidhaa haijapatikana kwenye katalogi ya duka. Hakiki jina la bidhaa.";
      return "Draft ya manunuzi haikuweza kutengenezwa. Hakiki kiasi na gharama.";
    }
    const po=created.data;
    return ["DRAFT YA MANUNUZI IMETENGENEZWA ✓","Rejea: "+po.order_reference,"Supplier: "+poCreateMatch[1].trim(),
      "Bidhaa: "+po.product_name,"Kiasi: "+po.quantity,"Gharama ya kipande: "+po.unit_cost+" "+po.currency,
      "Jumla ya makadirio: "+po.total_cost+" "+po.currency,"Hali: DRAFT · IDHINI INASUBIRI",
      "Tuma PO IDHINI "+po.order_reference+" | sababu ya manunuzi ili ianze approval. PO TUMA itakubaliwa baada ya idhini tu."].join("\n");
  }

  const approvalRequestMatch=message.match(/^PO\s+IDHINI\s+([A-Z0-9-]{3,40})\s*\|\s*(.{3,500})$/i);
  if(approvalRequestMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kuomba idhini ya manunuzi kunaruhusiwa kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_request_purchase_approval",{
      p_shop_id:operator.shop_id,p_order_reference:approvalRequestMatch[1].toUpperCase(),
      p_sender_hash:senderHash,p_note:approvalRequestMatch[2].trim(),
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("Only draft")) return "PO hii haiwezi kuombewa idhini kwa sababu tayari imetumwa au haipo draft.";
      return "Ombi la idhini halikuhifadhiwa. Hakiki PO na hali yake.";
    }
    return "OMBI LA IDHINI YA MANUNUZI ✓\nPO: "+result.data.reference+"\nThamani: "+Number(result.data.amount).toLocaleString("en-US")+" "+result.data.currency+
      "\nHali: "+result.data.status.toUpperCase()+"\nSubiri idhini kabla ya kutumia PO TUMA.";
  }

  const approvalDecisionMatch=message.match(/^PO\s+KUBALI\s+([A-Z0-9-]{3,40})\s*\|\s*(.{3,500})$/i);
  if(approvalDecisionMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Idhini ya manunuzi inapatikana kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_approve_purchase_order",{
      p_shop_id:operator.shop_id,p_order_reference:approvalDecisionMatch[1].toUpperCase(),
      p_sender_hash:senderHash,p_note:approvalDecisionMatch[2].trim(),
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("manager approval limit")) return "Thamani ya PO imezidi kiwango cha meneja. Mmiliki ndiye anayepaswa kuidhinisha.";
      if(detail.includes("Monthly purchase budget exceeded")) return "Bajeti ya mwezi itazidi. Mmiliki anaweza kuidhinisha kwa kuandika PO KUBALI rejea | OVERRIDE BAJETI: sababu.";
      if(detail.includes("Requester cannot approve")) return "Huwezi kuidhinisha ombi lako mwenyewe. Meneja mwingine au mmiliki ahakiki.";
      if(detail.includes("Owner-requested")) return "Ombi lililotolewa na mmiliki lazima liidhinishwe na mmiliki.";
      return "Idhini haikukamilika. Hakiki ombi na ruhusa zako.";
    }
    return "PURCHASE ORDER IMEIDHINISHWA ✓\nRejea: "+result.data.reference+"\nThamani: "+Number(result.data.amount).toLocaleString("en-US")+" "+result.data.currency+
      "\nAliyeidhinisha: "+String(operator.operator_role).toUpperCase()+"\nSasa PO inaweza kutumwa kwa supplier kwa PO TUMA "+result.data.reference+".";
  }

  const approvalRejectMatch=message.match(/^PO\s+KATAA\s+([A-Z0-9-]{3,40})\s*\|\s*(.{3,500})$/i);
  if(approvalRejectMatch) {
    if (String(operator.operator_role || "").toLowerCase()!=="owner") return "Kukataa manunuzi kunaruhusiwa kwa mmiliki pekee.";
    const result=await admin.rpc("whatsapp_reject_purchase_order",{
      p_shop_id:operator.shop_id,p_order_reference:approvalRejectMatch[1].toUpperCase(),
      p_sender_hash:senderHash,p_note:approvalRejectMatch[2].trim(),
    });
    if(result.error) return "PO haikukataliwa. Hakiki kuwa ombi linasubiri idhini na sababu imeandikwa.";
    return "OMBI LA MANUNUZI LIMEKATALIWA ✓\nPO: "+result.data.reference+"\nSababu: "+approvalRejectMatch[2].trim()+"\nPO haitatumwa kwa supplier.";
  }

  if (/^MANUNUZI\s+IDHINI$/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Orodha ya idhini inapatikana kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_purchase_approval_snapshot",{p_shop_id:operator.shop_id});
    if(result.error) throw new Error("purchase_approval_snapshot_failed");
    const rows=Array.isArray(result.data?.pending)?result.data.pending:[];
    if(!rows.length) return "HAKUNA OMBI LA IDHINI LINALOSUBIRI.\nTumia MANUNUZI SERA kuona viwango vya idhini.";
    return ["MAOMBI YA IDHINI YA MANUNUZI",
      ...rows.slice(0,12).map((r:any)=>r.reference+" · "+r.supplier+"\n"+Number(r.amount).toLocaleString("en-US")+" "+r.currency+
        " · aliomba: "+String(r.requester_role||"").toUpperCase()+"\nTarehe: "+(r.requested_at||"haijulikani")),
      "Idhinisha: PO KUBALI PO-REF | sababu\nKataa (mmiliki): PO KATAA PO-REF | sababu"
    ].join("\n\n");
  }

  const monthlyBudgetMatch=message.match(/^MANUNUZI\s+BAJETI\s*\|\s*([A-Z]{3})\s*\|\s*([0-9]{1,14}(?:\.[0-9]{1,2})?|-)\s*$/i);
  if(monthlyBudgetMatch) {
    if (String(operator.operator_role || "").toLowerCase()!=="owner") return "Kuweka bajeti ya manunuzi kunaruhusiwa kwa mmiliki pekee.";
    const result=await admin.rpc("whatsapp_set_purchase_monthly_budget",{
      p_shop_id:operator.shop_id,p_currency:monthlyBudgetMatch[1].toUpperCase(),
      p_monthly_budget_limit:monthlyBudgetMatch[2]==="-"?null:Number(monthlyBudgetMatch[2]),p_sender_hash:senderHash,
    });
    if(result.error) return "Bajeti haikuhifadhiwa. Hakiki currency na kiasi.";
    return "BAJETI YA MANUNUZI IMEHIFADHIWA ✓\nCurrency: "+result.data.currency+
      "\nKikomo cha mwezi: "+(result.data.monthly_budget_limit==null?"hakuna kikomo":Number(result.data.monthly_budget_limit).toLocaleString("en-US")+" "+result.data.currency);
  }

  if (/^MANUNUZI\s+SERA$/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Sera za manunuzi zinapatikana kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_purchase_approval_snapshot",{p_shop_id:operator.shop_id});
    if(result.error) throw new Error("purchase_approval_policy_snapshot_failed");
    const rows=Array.isArray(result.data?.policies)?result.data.policies:[];
    return ["SERA ZA IDHINI YA MANUNUZI",
      "Kiwango cha meneja kikiwa hakijawekwa ni 0; mmiliki ndiye huidhinisha.",
      ...(rows.length?rows.map((r:any)=>r.currency+": meneja hadi "+Number(r.manager_approval_limit).toLocaleString("en-US")+" "+r.currency+" · bajeti ya mwezi: "+(r.monthly_budget_limit==null?"haijawekwa":Number(r.monthly_budget_limit).toLocaleString("en-US")+" "+r.currency)):["Hakuna sera maalum iliyowekwa."]),
      ...(Array.isArray(result.data?.month_spend)?result.data.month_spend.map((r:any)=>"Matumizi yaliyoidhinishwa mwezi huu: "+Number(r.amount).toLocaleString("en-US")+" "+r.currency):[]),
      "Mmiliki: MANUNUZI KIWANGO | TZS | kiasi",
      "Mmiliki: MANUNUZI BAJETI | TZS | kiasi au - kuondoa kikomo"
    ].join("\n");
  }

  const policyMatch=message.match(/^MANUNUZI\s+KIWANGO\s*\|\s*([A-Z]{3})\s*\|\s*([0-9]{1,14}(?:\.[0-9]{1,2})?)$/i);
  if(policyMatch) {
    if (String(operator.operator_role || "").toLowerCase()!=="owner") return "Kubadilisha kiwango cha idhini kunaruhusiwa kwa mmiliki pekee.";
    const result=await admin.rpc("whatsapp_set_purchase_approval_policy",{
      p_shop_id:operator.shop_id,p_currency:policyMatch[1].toUpperCase(),
      p_manager_approval_limit:Number(policyMatch[2]),p_sender_hash:senderHash,
    });
    if(result.error) return "Sera haikuhifadhiwa. Hakiki currency na kiasi.";
    return "SERA YA MANUNUZI IMEHIFADHIWA ✓\nCurrency: "+result.data.currency+
      "\nMeneja anaweza kuidhinisha hadi "+Number(result.data.manager_approval_limit).toLocaleString("en-US")+" "+result.data.currency+
      "\nZaidi ya hapo: mmiliki lazima aidhinishe.";
  }

  if (/^PO\s+TUMA\s+([A-Z0-9-]{3,40})$/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kutuma purchase order kunaruhusiwa kwa mmiliki au meneja pekee.";
    const ref=message.match(/^PO\s+TUMA\s+([A-Z0-9-]{3,40})$/i)![1];
    const result=await admin.rpc("whatsapp_submit_purchase_order",{p_shop_id:operator.shop_id,p_order_reference:ref,p_actor_user_id:operator.user_id || null});
    if(result.error) {
      if((result.error.message||"").includes("approval required")) return "PO hii bado haijaidhinishwa. Tumia PO IDHINI rejea | sababu, kisha PO KUBALI rejea | sababu."; if((result.error.message||"").includes("Only draft")) return "Oda hii tayari imeshatumwa au imepokelewa. Angalia MANUNUZI.";
      return "Oda haijabadilishwa kuwa imetumwa. Hakiki rejea yake.";
    }
    return "PURCHASE ORDER IMETHIBITISHWA KUWA IMETUMWA ✓\nRejea: "+result.data.reference+"\nWeka tarehe ya ahadi kwa PO AHIDI "+result.data.reference+" | YYYY-MM-DD. Bidhaa zikifika tumia PO POKEA KAGUZI "+result.data.reference+" | bidhaa | zilizofika | zilizoharibika | location | maelezo.";
  }

  if (/^LOCATIONS$/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Orodha ya locations inapatikana kwa mmiliki au meneja pekee.";
    const snapshot=await admin.rpc("whatsapp_purchase_order_snapshot",{p_shop_id:operator.shop_id});
    if(snapshot.error) throw new Error("purchase_location_snapshot_failed");
    const locations=Array.isArray(snapshot.data?.locations)?snapshot.data.locations:[];
    return locations.length ? "LOCATIONS ZA STOCK\n"+locations.map((name:string,i:number)=>(i+1)+". "+name).join("\n") : "Hakuna location hai ya stock. Tengeneza location kupitia mfumo wa inventory kwanza.";
  }

  const commitmentMatch=message.match(/^PO\s+AHIDI\s+([A-Z0-9-]{3,40})\s*\|\s*(\d{4}-\d{2}-\d{2})$/i);
  if(commitmentMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kuweka tarehe ya ahadi kunaruhusiwa kwa mmiliki au meneja pekee.";
    const dateValue=commitmentMatch[2];
    const parsedDate=new Date(dateValue+"T00:00:00Z");
    if(Number.isNaN(parsedDate.getTime()) || parsedDate.toISOString().slice(0,10)!==dateValue) return "Tarehe si sahihi. Tumia muundo YYYY-MM-DD, mfano 2026-12-20.";
    const result=await admin.rpc("whatsapp_set_purchase_order_commitment",{
      p_shop_id:operator.shop_id,p_order_reference:commitmentMatch[1].toUpperCase(),
      p_expected_delivery_date:dateValue,p_actor_user_id:operator.user_id || null,
    });
    if(result.error) return "Tarehe ya ahadi haijahifadhiwa. Hakiki PO iliyotumwa na tarehe isiwe ya zamani.";
    return "TAREHE YA AHADI IMEHIFADHIWA ✓\nPO: "+result.data.reference+"\nSupplier ameahidi kuleta bidhaa: "+result.data.expected_delivery_date+"\nTarehe hii itatumika kupima uwasilishaji kwa wakati.";
  }

  const variantClaimOpenMatch=message.match(/^CLAIM\s+FUNGUA\s+VARIANT\s+([A-Z0-9-]{3,40})\s*\|\s*(.{1,160}?)\s*\|\s*(.{1,120}?)\s*\|\s*([0-9]{1,10})\s*\|\s*(.{3,500})$/i);
  if(variantClaimOpenMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role||"").toLowerCase())) return "Kufungua dai la variant kunaruhusiwa kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_open_variant_supplier_claim",{
      p_sender_hash:senderHash,p_order_reference:variantClaimOpenMatch[1].toUpperCase(),
      p_product_name:variantClaimOpenMatch[2].trim(),p_variant_name:variantClaimOpenMatch[3].trim(),
      p_quantity:Number(variantClaimOpenMatch[4]),p_claim_reason:variantClaimOpenMatch[5].trim(),
      p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"supplier-variant-claim-open"),
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("No damaged inspected variant receipt")) return "Hakuna receipt ya variant yenye kasoro kwenye PO hiyo. Kwanza tumia PO POKEA VARIANT KAGUZI.";
      if(detail.includes("exceeds unclaimed damaged variant units")) return "Kiasi cha dai kimezidi variant zilizoharibika ambazo bado hazijadai. Tuma CLAIMS.";
      if(detail.includes("variant not found")) return "Bidhaa/variant haipo kwenye PO hiyo.";
      return "Dai la variant halikufunguliwa. Hakiki PO, bidhaa, variant, kiasi na sababu.";
    }
    return ["DAI LA VARIANT KWA SUPPLIER LIMEFUNGULIWA ✓","Dai: "+result.data.reference,
      "Supplier: "+result.data.supplier,"PO: "+result.data.purchase_order,
      "Bidhaa: "+result.data.product,"Variant: "+result.data.variant,
      "Kiasi kinachodaiwa: "+result.data.quantity_claimed,
      "Kilichobaki bila dai: "+result.data.remaining_damaged_units,"Hali: OPEN",
      "Supplier akijibu tumia CLAIM JIBU "+result.data.reference+" | KUBALI/KATAA | replacement/refund/credit_note/no_recovery | maelezo."].join("\n");
  }

  const claimOpenMatch=message.match(/^CLAIM\s+FUNGUA\s+([A-Z0-9-]{3,40})\s*\|\s*(.{1,160}?)\s*\|\s*([0-9]{1,10})\s*\|\s*(.{3,500})$/i);
  if(claimOpenMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kufungua madai ya supplier kunaruhusiwa kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_open_supplier_claim",{
      p_shop_id:operator.shop_id,p_order_reference:claimOpenMatch[1].toUpperCase(),
      p_product_name:claimOpenMatch[2].trim(),p_quantity:Number(claimOpenMatch[3]),
      p_claim_reason:claimOpenMatch[4].trim(),p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"supplier-claim-open"),
      p_actor_user_id:operator.user_id || null,
    });
    if(result.error) {
      const detail=result.error.message || "";
      if(detail.includes("No damaged inspected receipt")) return "Hakuna receipt ya bidhaa iliyoharibika iliyokaguliwa kwenye PO hiyo. Kwanza tumia PO POKEA KAGUZI.";
      if(detail.includes("exceeds unclaimed damaged units")) return "Kiasi cha dai kimezidi bidhaa zilizoharibika ambazo bado hazijadai. Tuma CLAIMS kuona madai yaliyopo.";
      if(detail.includes("Product not found")) return "Bidhaa haipo ndani ya PO hiyo.";
      return "Dai halikufunguliwa. Hakiki PO, bidhaa, kiasi na sababu.";
    }
    return [
      "DAI LA SUPPLIER LIMEFUNGULIWA ✓",
      "Dai: "+result.data.reference,
      "Supplier: "+result.data.supplier,
      "PO: "+result.data.purchase_order,
      "Bidhaa: "+result.data.product,
      "Kiasi kinachodaiwa: "+result.data.quantity_claimed,
      "Kilichobaki bila dai: "+result.data.remaining_damaged_units,
      "Hali: OPEN",
      "Supplier akijibu tumia CLAIM JIBU "+result.data.reference+" | KUBALI/KATAA | replacement/refund/credit_note/no_recovery | maelezo."
    ].join("\n");
  }

  const claimResponseMatch=message.match(/^CLAIM\s+JIBU\s+(SC-[A-Z0-9]{8})\s*\|\s*(KUBALI|KATAA)\s*\|\s*(replacement|refund|credit_note|no_recovery)\s*\|\s*(.{3,500})$/i);
  if(claimResponseMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kurekodi jibu la supplier kunaruhusiwa kwa mmiliki au meneja pekee.";
    const accepted=claimResponseMatch[2].toUpperCase()==="KUBALI";
    const result=await admin.rpc("whatsapp_respond_supplier_claim",{
      p_shop_id:operator.shop_id,p_claim_reference:claimResponseMatch[1].toUpperCase(),
      p_supplier_accepted:accepted,p_resolution_method:claimResponseMatch[3].toLowerCase(),
      p_note:claimResponseMatch[4].trim(),p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"supplier-claim-response"),
      p_actor_user_id:operator.user_id || null,
    });
    if(result.error) return "Jibu halikuhifadhiwa. Hakiki rejea ya dai, hali yake na aina ya suluhisho.";
    return "JIBU LA SUPPLIER LIMEREKODIWA ✓\nDai: "+result.data.reference+"\nHali: "+result.data.status.toUpperCase()+"\nSuluhisho lililopangwa: "+result.data.expected_resolution+"\n"+(accepted?"Baada ya replacement/refund/credit note kutekelezwa kweli, tumia CLAIM FUNGA "+result.data.reference+" | maelezo ya ushahidi.":"Supplier amekataa dai; hakuna refund au stock iliyobadilishwa moja kwa moja.");
  }

  const claimReturnMatch=message.match(/^CLAIM\s+RUDISHA\s+(SC-[A-Z0-9]{8})\s*\|\s*([0-9]{1,10})\s*\|\s*(.{3,500})$/i);
  if(claimReturnMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kurekodi kurudisha bidhaa kwa supplier kunaruhusiwa kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_return_supplier_claim_goods",{
      p_shop_id:operator.shop_id,p_claim_reference:claimReturnMatch[1].toUpperCase(),
      p_quantity:Number(claimReturnMatch[2]),p_note:claimReturnMatch[3].trim(),
      p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"supplier-claim-return"),p_actor_user_id:operator.user_id || null,
    });
    if(result.error) return "Bidhaa hazijarekodiwa kurudishwa. Hakiki dai limekubaliwa na kiasi kilichozuiwa kwenye stock.";
    return "BIDHAA ZIMERUDISHWA KWA SUPPLIER ✓\nDai: "+result.data.reference+"\nZilizorudishwa sasa: "+result.data.quantity_returned_now+
      "\nJumla zilizorudishwa: "+result.data.quantity_returned_total+"/"+result.data.quantity_claimed+
      "\nOn-hand sasa: "+result.data.on_hand_after+" · Blocked sasa: "+result.data.blocked_after+
      "\nInventory ledger imerekodi adjustment_out.";
  }

  const claimReplacementMatch=message.match(/^CLAIM\s+BADILISHA\s+(SC-[A-Z0-9]{8})\s*\|\s*(.{1,120}?)\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,10})\s*\|\s*(.{3,500})$/i);
  if(claimReplacementMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kupokea bidhaa za kubadilishiwa kunaruhusiwa kwa mmiliki au meneja pekee.";
    const received=Number(claimReplacementMatch[3]),damaged=Number(claimReplacementMatch[4]);
    if(damaged>received) return "Bidhaa zilizoharibika haziwezi kuzidi zilizofika.";
    const result=await admin.rpc("whatsapp_receive_supplier_claim_replacement",{
      p_shop_id:operator.shop_id,p_claim_reference:claimReplacementMatch[1].toUpperCase(),
      p_location_name:claimReplacementMatch[2].trim(),p_quantity:received,p_quantity_damaged:damaged,
      p_note:claimReplacementMatch[5].trim(),p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"supplier-claim-replacement"),
      p_actor_user_id:operator.user_id || null,
    });
    if(result.error) return "Bidhaa za kubadilishiwa hazijapokelewa. Hakiki dai limekubaliwa kwa replacement, location na kiasi kilichobaki.";
    return "BIDHAA ZA KUBADILISHIWA ZIMEPOKELEWA ✓\nDai: "+result.data.reference+
      "\nZilizofika: "+result.data.quantity_received_now+" · Nzuri: "+result.data.quantity_good_now+
      " · Zenye kasoro: "+result.data.quantity_damaged_now+
      "\nJumla nzuri zilizopokelewa: "+result.data.good_replacements_total+"/"+result.data.quantity_claimed+
      "\nStock inayopatikana: "+result.data.available+" · Zilizozuiwa: "+result.data.blocked+
      "\nHali ya dai: "+result.data.status.toUpperCase();
  }

  const claimCloseMatch=message.match(/^CLAIM\s+FUNGA\s+(SC-[A-Z0-9]{8})\s*\|\s*(.{3,500})$/i);
  if(claimCloseMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kufunga dai kunaruhusiwa kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_settle_supplier_claim",{
      p_shop_id:operator.shop_id,p_claim_reference:claimCloseMatch[1].toUpperCase(),
      p_settlement_note:claimCloseMatch[2].trim(),p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"supplier-claim-settle"),
      p_actor_user_id:operator.user_id || null,
    });
    if(result.error) return "Dai halijafungwa. Hakikisha supplier alikubali dai na suluhisho limetekelezwa kweli.";
    return "DAI LIMEFUNGWA ✓\nRejea: "+result.data.reference+"\nSuluhisho: "+result.data.resolution_method+"\nKiasi kilichodaiwa: "+result.data.quantity_claimed+"\nMaelezo yamehifadhiwa kwenye audit trail. Hakuna malipo au stock iliyobadilishwa na mfumo.";
  }

  if(/^CLAIMS$/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Orodha ya madai inapatikana kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_supplier_claim_snapshot",{p_shop_id:operator.shop_id});
    if(result.error) throw new Error("supplier_claim_snapshot_failed");
    const rows=Array.isArray(result.data?.claims)?result.data.claims:[];
    if(!rows.length) return "MADAI YA SUPPLIER\nBado hakuna madai yaliyofunguliwa. Fungua kwa CLAIM FUNGUA PO | bidhaa | kiasi | sababu.";
    return [
      "MADAI YA SUPPLIER",
      "Yasiyojibiwa: "+result.data.open_count+" · Yaliyokubaliwa: "+result.data.accepted_count,
      "Yaliyokataliwa: "+result.data.rejected_count+" · Yaliyofungwa: "+result.data.settled_count,
      ...rows.slice(0,10).map((row:any)=>row.reference+" · "+row.status.toUpperCase()+"\n"+row.supplier+" / "+row.purchase_order+" / "+row.product+(row.variant?" · "+row.variant:"")+"\nDai: "+row.quantity_claimed+" · Zilizorudishwa: "+(row.quantity_returned||0)+"\nReplacement nzuri: "+(row.replacement_good_units||0)+" · Zenye kasoro: "+(row.replacement_damaged_units||0)+"\nSuluhisho: "+(row.expected_resolution||"bado")+"\nSababu: "+row.reason)
    ].join("\n\n");
  }

  const variantInspectedReceiveMatch=message.match(/^PO\s+POKEA\s+VARIANT\s+KAGUZI\s+([A-Z0-9-]{3,40})\s*\|\s*(.{1,160}?)\s*\|\s*(.{1,120}?)\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,10})\s*\|\s*(.{1,120}?)(?:\s*\|\s*(.{0,500}))?$/i);
  if(variantInspectedReceiveMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role||"").toLowerCase())) return "Upokeaji wa PO za variant unaruhusiwa kwa mmiliki au meneja pekee.";
    const received=Number(variantInspectedReceiveMatch[4]),damaged=Number(variantInspectedReceiveMatch[5]);
    if(damaged>received) return "Kiasi kilichoharibika hakiwezi kuzidi kiasi kilichofika.";
    const result=await admin.rpc("whatsapp_receive_variant_purchase_order_inspected",{
      p_sender_hash:senderHash,p_order_reference:variantInspectedReceiveMatch[1].toUpperCase(),
      p_product_name:variantInspectedReceiveMatch[2].trim(),p_variant_name:variantInspectedReceiveMatch[3].trim(),
      p_quantity_received:received,p_quantity_damaged:damaged,p_location_name:variantInspectedReceiveMatch[6].trim(),
      p_quality_note:variantInspectedReceiveMatch[7]?.trim()||null,p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"variant-purchase-receive:"+variantInspectedReceiveMatch[1].toUpperCase()),
    });
    if(result.error) {
      const detail=result.error.message||"";
      if(detail.includes("exceeds outstanding")) return "Kiasi kimezidi kilichobaki kwenye PO ya variant. Angalia MANUNUZI.";
      if(detail.includes("must be submitted")) return "Kwanza tuma PO kwa supplier kwa PO TUMA "+variantInspectedReceiveMatch[1].toUpperCase()+".";
      if(detail.includes("variant not found")) return "Bidhaa na variant hazilingani na mstari wa PO.";
      if(detail.includes("location not found")) return "Location haipo au haijawashwa. Tuma LOCATIONS kuona majina sahihi.";
      return "Upokeaji wa variant haukufaulu. Hakiki PO, variant, kiasi na location.";
    }
    return ["GOODS RECEIPT YA VARIANT IMEFANIKIWA ✓","PO: "+result.data.reference,
      "Bidhaa: "+result.data.product,"Variant: "+result.data.variant,
      "Zilizofika: "+result.data.quantity_received_now,
      "Nzuri zimeingia variant stock: "+result.data.quantity_good_now,
      "Zilizoharibika zimezuiwa: "+result.data.quantity_damaged_now,
      "Variant on-hand: "+result.data.on_hand,"Inayopatikana: "+result.data.available_after_receipt,
      "Location: "+result.data.location,"PO status: "+result.data.status.toUpperCase(),
      "Receipt na inventory ledger zimehifadhiwa."].join("\n");
  }

  const inspectedReceiveMatch=message.match(/^PO\s+POKEA\s+KAGUZI\s+([A-Z0-9-]{3,40})\s*\|\s*(.{1,160}?)\s*\|\s*([0-9]{1,10})\s*\|\s*([0-9]{1,10})\s*\|\s*(.{1,120}?)(?:\s*\|\s*(.{0,500}))?$/i);
  if(inspectedReceiveMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Ukaguzi na upokeaji wa bidhaa unaruhusiwa kwa mmiliki au meneja pekee.";
    const receivedQuantity=Number(inspectedReceiveMatch[3]);
    const damagedQuantity=Number(inspectedReceiveMatch[4]);
    if(damagedQuantity>receivedQuantity) return "Kiasi kilichoharibika hakiwezi kuzidi kiasi kilichofika.";
    const result=await admin.rpc("whatsapp_receive_purchase_order_inspected",{
      p_shop_id:operator.shop_id,p_order_reference:inspectedReceiveMatch[1].toUpperCase(),
      p_product_name:inspectedReceiveMatch[2].trim(),p_quantity_received:receivedQuantity,
      p_quantity_damaged:damagedQuantity,p_location_name:inspectedReceiveMatch[5].trim(),
      p_quality_note:inspectedReceiveMatch[6]?.trim() || null,p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"purchase-receive-inspected:"+inspectedReceiveMatch[1].toUpperCase()),
      p_actor_user_id:operator.user_id || null,
    });
    if(result.error) {
      const detail=result.error.message || "";
      if(detail.includes("exceeds outstanding")) return "Kiasi kilichofika kimezidi kilichobaki kwenye PO. Angalia MANUNUZI.";
      if(detail.includes("must be submitted")) return "Kwanza tuma PO kwa supplier kwa amri PO TUMA rejea.";
      if(detail.includes("location not found")) return "Location haipo au haijawashwa. Tuma LOCATIONS kuona majina sahihi.";
      if(detail.includes("Product not found")) return "Bidhaa hiyo haipo ndani ya PO uliyoitaja.";
      return "Upokeaji wa ukaguzi haukufaulu. Hakiki rejea, kiasi, kasoro na location.";
    }
    return [
      "GOODS RECEIPT + QUALITY CHECK IMEFANIKIWA ✓",
      "PO: "+result.data.reference,
      "Bidhaa: "+result.data.product,
      "Zilizofika: "+result.data.quantity_received_now,
      "Nzuri zilizoingia stock: "+result.data.quantity_good_now,
      "Zilizoharibika zimezuiwa: "+result.data.quantity_damaged_now,
      "Hali ya ubora: "+result.data.quality_status.toUpperCase(),
      "Stock inayouzwa sasa: "+result.data.available_after_receipt,
      "On-hand: "+result.data.on_hand+" · Blocked: +"+result.data.blocked_added,
      "Location: "+result.data.location,
      "PO status: "+result.data.status.toUpperCase(),
      "Ukaguzi umehifadhiwa kwenye receipt na inventory ledger."
    ].join("\n");
  }

  const receiveMatch=message.match(/^PO\s+POKEA\s+([A-Z0-9-]{3,40})\s*\|\s*(.{1,160}?)\s*\|\s*([0-9]{1,10})\s*\|\s*(.{1,120})$/i);
  if(receiveMatch) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Kupokea bidhaa kunaruhusiwa kwa mmiliki au meneja pekee.";
    const result=await admin.rpc("whatsapp_receive_purchase_order",{
      p_shop_id:operator.shop_id,p_order_reference:receiveMatch[1].toUpperCase(),p_product_name:receiveMatch[2].trim(),
      p_quantity:Number(receiveMatch[3]),p_location_name:receiveMatch[4].trim(),p_request_id:await whatsappMessageRequestId(senderHash,idempotencyKey,"purchase-receive:"+receiveMatch[1].toUpperCase()),
      p_actor_user_id:operator.user_id || null,
    });
    if(result.error) {
      const detail=result.error.message || "";
      if(detail.includes("exceeds outstanding")) return "Kiasi kimezidi kilichobaki kwenye purchase order. Angalia MANUNUZI.";
      if(detail.includes("must be submitted")) return "Kwanza thibitisha kuwa oda imetumwa kwa supplier: PO TUMA "+receiveMatch[1];
      if(detail.includes("location not found")) return "Location haipo au haijawashnayn. Tuma LOCATIONS kuona majina sahihi.";
      if(detail.includes("Product not found")) return "Bidhaa hiyo haipo ndani ya purchase order uliyoitaja.";
      return "Bidhaa haijapokelewa. Hakiki rejea, kiasi na location kisha jaribu tena.";
    }
    return ["GOODS RECEIPT IMEFANIKIWA ✓","Rejea ya manunuzi: "+result.data.reference,"Bidhaa: "+result.data.product,
      "Imepokelewa sasa: "+result.data.quantity_received_now,"Jumla iliyopokelewa: "+result.data.quantity_received_total+"/"+result.data.quantity_ordered,
      "Iliyobaki: "+result.data.remaining,"Location: "+result.data.location,"Stock iliyopo: "+result.data.on_hand,
      "Hali ya manunuzi: "+result.data.status.toUpperCase(),"Inventory ledger imeandikwa."].join("\n");
  }

  if (/^(MANUNUZI|PURCHASE ORDERS)$/i.test(message)) {
    if (!["owner","manager"].includes(String(operator.operator_role || "").toLowerCase())) return "Taarifa za manunuzi zinapatikana kwa mmiliki au meneja pekee.";
    const snapshot=await admin.rpc("whatsapp_purchase_order_snapshot",{p_shop_id:operator.shop_id});
    if(snapshot.error) throw new Error("purchase_order_snapshot_failed");
    const rows=Array.isArray(snapshot.data?.orders)?snapshot.data.orders:[];
    return rows.length ? "MANUNUZI YA DUKA\n"+rows.slice(0,10).map((po:any)=>po.reference+" · "+po.status.toUpperCase()+" · IDHINI: "+String(po.approval_status||"pending").toUpperCase()+"\n"+po.supplier+" — "+po.product+(po.variant?" · "+po.variant:"")+"\n"+po.quantity_received+"/"+po.quantity_ordered+" received · "+po.total_cost+" "+po.currency).join("\n\n") : "Bado hakuna PO. Tumia PO ANZA supplier | bidhaa | kiasi | gharama, au PO ANZA VARIANT supplier | bidhaa | variant | kiasi | gharama.";
  }

  if (/^(MENYU|MENU|MSAADA|HELP)$/i.test(message)) {
    return [
      "KHAN DIGITAL · " + String(operator.shop_name).toUpperCase(),
      "Amri zinazopatikana:",
      "MUHTASARI — muhtasari wa biashara",
      "FEDHA — muhtasari wa fedha (mmiliki pekee)",
      "RIPOTI FEDHA — ripoti ya siku 30 (mmiliki pekee)",
      "MATUMIZI kiasi | maelezo — rekodi matumizi (mmiliki pekee)",
      "RIPOTI — takwimu za oda na shughuli za siku 7 zilizopita",
      "UJUMBE — hali ya taarifa za oda kwa wateja",
      "KAMPENI ANZA jina | ujumbe — hifadhi draft ya tangazo",
      "KAMPENI ORODHA — angalia kampeni zako",
      "INTEL — bidhaa zinazouza, stock ndogo na delivery zinazochelewa",
      "AKILI [7|30|90] — uchambuzi wa siku 7, 30 au 90 za mauzo, bidhaa, stock, delivery na madeni",
      "REORDER — makadirio ya stock ya kuagiza tena",
      "SUPPLIER ONGEZA jina | simu | maelezo — sajili supplier",
      "SUPPLIERS — orodha ya suppliers",
      "SUPPLIER RIPOTI — pima historia ya manunuzi, muda wa kupokea na kiwango cha kupokea",
      "SUPPLIER FEDHA — ankara, malipo, credit notes na deni lililobaki",
      "PO ANKARA PO-REF | namba | kiasi | YYYY-MM-DD | YYYY-MM-DD/- — sajili invoice ya supplier",
      "PO LIPA SI-REF | kiasi | cash/bank_transfer/mobile_money/cheque/other | reference/- | maelezo — rekodi awamu ya malipo",
      "PO CREDIT SI-REF | SC-REF | namba ya credit note | kiasi | maelezo — punguza deni kwa credit note iliyokubaliwa",
      "CLAIM FUNGUA PO | bidhaa | kiasi | sababu — fungua dai la bidhaa mbovu",
      "CLAIM FUNGUA VARIANT PO | bidhaa | variant | kiasi | sababu — fungua dai la variant mbovu",
      "CLAIMS — fuatilia madai ya supplier",
      "CLAIM JIBU ref | KUBALI/KATAA | replacement/refund/credit_note/no_recovery | maelezo — rekodi jibu",
      "CLAIM FUNGA ref | ushahidi wa suluhisho lililotekelezwa — funga dai",
      "CLAIM RUDISHA ref | kiasi | maelezo — rekodi kurudisha bidhaa mbovu kwa supplier",
      "CLAIM BADILISHA ref | location | zilizofika | zilizoharibika | maelezo — pokea bidhaa za kubadilishiwa",
      "BRANCH RUHUSA 2557XXXXXXXX | location — mpe staff ruhusa ya tawi",
      "BRANCH ONDOA 2557XXXXXXXX | location — ondoa ruhusa ya tawi",
      "OMBI ANZA location | sababu — anzisha ombi la bidhaa la tawi",
      "OMBI BIDHAA ref | bidhaa | kiasi | gharama — ongeza bidhaa kwenye ombi",
      "OMBI TUMA ref — peleka ombi makao makuu",
      "OMBI ORODHA — maombi na mahitaji yaliyokusanywa",
      "OMBI UGAVI — mapendekezo ya kuhamisha stock ya ziada kati ya matawi kabla ya kununua",
      "UGAVI ANZA chanzo | lengwa | bidhaa | kiasi | sababu — tengeneza uhamisho wa stock",
      "UGAVI TUMA TR-REF — toa stock kutoka ghala la chanzo",
      "UGAVI POKEA TR-REF | nzuri | mbovu | zimepotea | maelezo — pokea mzigo kwa awamu",
      "OMBI IDHINISHA ref | maelezo — idhinisha ombi",
      "OMBI KATAA ref | sababu — kataa ombi",
      "OMBI GEUZA ref | supplier — geuza ombi lililoidhinishwa kuwa PO",
      "PO ANZA supplier | bidhaa | kiasi | gharama ya kipande — tengeneza draft",
      "PO ANZA VARIANT supplier | bidhaa | variant | kiasi | gharama ya kipande — tengeneza draft ya variant",
      "PO ONGEZA VARIANT PO-REF | bidhaa | variant | kiasi | gharama — ongeza mstari kwenye draft ya PO",
      "MANUNUZI — angalia purchase orders",
      "PO TUMA rejea — thibitisha kuwa umetuma oda kwa supplier",
      "PO IDHINI rejea | maelezo — omba idhini ya manunuzi kabla ya kutuma",
      "MANUNUZI IDHINI — orodha ya maombi yanayosubiri",
      "PO KUBALI rejea | sababu — idhinisha (kwa kiwango cha meneja au mmiliki)",
      "PO KATAA rejea | sababu — kataa ombi (mmiliki)",
      "MANUNUZI SERA — angalia viwango vya idhini",
      "MANUNUZI KIWANGO | TZS | kiasi — weka kikomo cha idhini ya meneja (mmiliki)",
      "MANUNUZI BAJETI | TZS | kiasi/- — weka au ondoa bajeti ya mwezi (mmiliki)",
      "PO AHIDI rejea | YYYY-MM-DD — hifadhi tarehe ya ahadi ya supplier",
      "PO POKEA KAGUZI rejea | bidhaa | zilizofika | zilizoharibika | location | maelezo — kagua mzigo",
      "LOCATIONS — angalia maeneo ya stock",
      "PO POKEA rejea | bidhaa | kiasi | location — pokea bidhaa zilizofika",
      "BIDHAA — bidhaa 10 za karibuni",
      "MAKUNDI — angalia makundi ya bidhaa",
      "ONGEZA KUNDI jina — tengeneza kundi",
      "WEKA KUNDI bidhaa | kundi — pangia bidhaa kundi kwa uthibitisho",
      "FICHA BIDHAA jina — ficha bidhaa kwa wateja",
      "WEKA BIDHAA jina — rudisha bidhaa kwenye katalogi",
      "ODA — oda 5 za karibuni",
      "DELIVERY ODA | hatua | courier | simu — simamia delivery",
      "MAENEO STOCK — orodha ya matawi na maghala unayoruhusiwa kuona",
      "STOCK — angalia jumla ya stock ya maeneo yote",
      "STOCK ENEO jina — angalia stock ya tawi au ghala moja",
      "WEKA STOCK jina | kiasi | eneo — weka stock eneo maalum",
      "ONGEZA STOCK jina | kiasi | eneo — ongeza stock eneo maalum",
      "PUNGUZA STOCK jina | kiasi | eneo — punguza stock eneo maalum",
      "STOCK VARIANTS — angalia stock ya kila size/rangi/model",
      "STOCK VARIANT ENEO jina — angalia variants za eneo moja",
      "WEKA VARIANT STOCK bidhaa | variant | kiasi | eneo — weka stock ya chaguo",
      "ONGEZA VARIANT STOCK bidhaa | variant | kiasi | eneo — ongeza stock ya chaguo",
      "PUNGUZA VARIANT STOCK bidhaa | variant | kiasi | eneo — punguza stock ya chaguo",
      "ONGEZA jina la bidhaa | bei — ongeza bidhaa",
      "BEI jina la bidhaa | bei mpya — badilisha bei",
      "THIBITISHA ODA rejea — kubali oda",
      "KAMILISHA ODA rejea — kamilisha oda",
      "UTIMIZAJI ODA rejea — angalia kiasi kilichotumwa, kilichoharibika, kilichopotea na kilichobaki",
      "TUMA ODA rejea | namba ya bidhaa | kiasi — tuma bidhaa kwa awamu baada ya kuthibitisha",
      "GHAIRI ODA rejea — ghairi oda",
      "DENI — angalia madeni ya wateja",
      "DENI ONGEZA jina | simu | rejea | kiasi — sajili deni la oda",
      "DUKA — angalia taarifa na kiungo cha duka",
      "BADILI DUKA JINA|MAELEZO|ANWANI|SIMU|SARAFU | thamani — sasisha taarifa za duka kwa uthibitisho",
      "THIBITISHA msimbo — thibitisha mabadiliko",
      "GHAIRI msimbo — kataa mabadiliko",
      "",
      "Mfano: ONGEZA Sukari 1kg | 3000",
    ].join("\n");
  }

  if (/^(REORDER|AGIZA TENA|MAKADIRIO YA STOCK)$/i.test(message)) {
    if (!["owner", "manager"].includes(String(operator.operator_role || "").toLowerCase())) {
      return "Mapendekezo ya kuagiza stock yanapatikana kwa mmiliki na meneja pekee.";
    }
    const result = await admin.rpc("whatsapp_smart_reorder_snapshot", {
      p_shop_id: operator.shop_id,
      p_lookback_days: 30,
      p_target_cover_days: 14,
    });
    if (result.error) throw new Error("whatsapp_smart_reorder_failed");
    const forecast = result.data || {};
    const rows = Array.isArray(forecast.recommendations) ? forecast.recommendations : [];
    const urgent = rows.filter((row: any) => row.recommendation === "reorder_now");
    const soon = rows.filter((row: any) => row.recommendation === "reorder_soon");
    const noHistory = rows.filter((row: any) => row.recommendation === "insufficient_sales_history");
    const formatRow = (row: any) => {
      const cover = row.estimated_days_of_cover == null ? "haijulikani" : row.estimated_days_of_cover + " siku";
      return row.product_name + " — stock " + row.available +
        ", wastani " + row.average_daily_units + "/siku, inatosha " + cover +
        (row.suggested_reorder_units == null ? "" : ", pendekezo " + row.suggested_reorder_units + " vipande");
    };
    return [
      "SMART REORDER · SIKU 30 ZA HISTORIA",
      "Lengo: kuwa na stock ya takriban siku " + forecast.target_cover_days,
      "Bidhaa zinazohitaji kuagizwa sasa: " + (forecast.reorder_now_count || 0),
      ...(urgent.length ? urgent.slice(0, 6).map((row: any) => "🔴 " + formatRow(row)) : ["Hakuna bidhaa iliyovuka kiwango cha tahadhari."]),
      "",
      "ZIAGIZWE KARIBU",
      ...(soon.length ? soon.slice(0, 6).map((row: any) => "🟠 " + formatRow(row)) : ["Hakuna bidhaa iliyokadiriwa kuhitaji kuagizwa ndani ya siku 14."]),
      "",
      "HAZINA HISTORIA YA MAUZO YA KUTOSHA",
      ...(noHistory.length ? noHistory.slice(0, 4).map((row: any) => row.product_name + " — weka kumbukumbu za mauzo kwanza.") : ["Hakuna."]),
      "",
      "Makadirio yanatumia oda zilizolipwa na kuthibitishwa ndani ya siku 30 pamoja na stock inayopatikana. Haya si oda ya kununua; hakiki supplier, muda wa usafirishaji na fedha kabla ya kuagiza."
    ].join("\n").slice(0, 3800);
  }

  const intelligenceMatch = message.match(/^(?:INTEL|AKILI|AKILI YA BIASHARA|BUSINESS INTELLIGENCE)(?:\s+(7|30|90))?$/i);
  if (intelligenceMatch) {
    if (!["owner", "manager"].includes(String(operator.operator_role || "").toLowerCase())) {
      return "Takwimu za kina zinapatikana kwa mmiliki na meneja wa duka pekee.";
    }
    const periodDays = Number(intelligenceMatch[1] || 7);
    const result = await admin.rpc("whatsapp_business_insights_snapshot", {
      p_shop_id: operator.shop_id,
      p_period_days: periodDays,
    });
    if (result.error) throw new Error("whatsapp_business_insights_failed");
    const insight = result.data || {};
    const salesRows = Array.isArray(insight.sales_by_shop_currency) ? insight.sales_by_shop_currency : [];
    const top = Array.isArray(insight.top_products_by_completed_orders) ? insight.top_products_by_completed_orders : [];
    const low = Array.isArray(insight.low_stock_products) ? insight.low_stock_products : [];
    const delayed = Array.isArray(insight.delayed_deliveries) ? insight.delayed_deliveries : [];
    const credit = Array.isArray(insight.customer_credit_outstanding_by_shop_currency) ? insight.customer_credit_outstanding_by_shop_currency : [];
    const sections = [
      periodDays === 7 ? "AKILI YA BIASHARA · SIKU 7" : "AKILI YA BIASHARA · SIKU " + periodDays,
      ...salesRows.map((row: any) =>
        "Oda: " + row.orders_total + " | Zimekamilika: " + row.orders_completed +
        " | Zimeghairiwa: " + row.orders_cancelled +
        "\nThamani ya oda zilizokamilishwa: " + money(row.fulfilled_sales_value, row.currency)
      ),
      "",
      "BIDHAA ZINAZOUZA ZAIDI (ODA ZILIZOKAMILIKA)",
      ...(top.length ? top.slice(0, 5).map((row: any, i: number) =>
        (i + 1) + ". " + row.product_name_snapshot + " — vipande " + row.units_sold
      ) : ["Bado hakuna oda zilizokamilika za kuonyesha."]),
      "",
      "STOCK INAYOKARIBIA KUISHA",
      ...(low.length ? low.slice(0, 5).map((row: any) =>
        row.product_name + " — inapatikana " + row.available + " (kiwango cha chini " + row.low_stock_threshold + ")"
      ) : ["Hakuna bidhaa ya stock iliyofuatiliwa iliyo chini ya kiwango chake."]),
      "",
      "DELIVERY ZINAZOCHELEWA: " + (insight.delayed_delivery_count || 0),
      ...(delayed.length ? delayed.slice(0, 5).map((row: any) =>
        row.order_reference + " — " + row.delivery_status
      ) : ["Hakuna delivery iliyovuka muda wa tahadhari."]),
      "",
      "MADENI YALIYOSALIA",
      ...(credit.length ? credit.map((row: any) =>
        money(row.outstanding, row.currency)
      ) : ["Hakuna salio la deni lililorekodiwa."]),
      "",
      "Huu ni muhtasari wa kusaidia maamuzi; mfumo haujabadilisha stock, oda wala fulfillment."
    ];
    return sections.join("\n").slice(0, 3800);
  }

  if (/^(RIPOTI|RIPOTI 7|REPORT)$/i.test(message)) {
    const result = await admin.rpc("whatsapp_manager_business_report", {
      p_sender_hash: senderHash,
    });
    if (result.error) {
      if ((result.error.message || "").includes("Permission denied")) {
        return "Ripoti za fedha zinapatikana kwa mmiliki na meneja wa duka pekee.";
      }
      throw new Error("whatsapp_business_report_failed");
    }
    const report = result.data || {};
    return [
      "RIPOTI YA BIASHARA · SIKU 7 ZILIZOPITA",
      "Oda zote: " + report.orders_total,
      "Zinazosubiri: " + report.orders_pending,
      "Zilizothibitishwa: " + report.orders_confirmed,
      "Zilizokamilika: " + report.orders_completed,
      "Zilizoghairiwa: " + report.orders_cancelled,
      "",
      "Thamani ya mauzo yaliyotokana na oda zilizokamilika: " + money(report.fulfilled_sales_value, currency),
      "Deni la wateja lililobaki (jumla): " + money(report.credit_outstanding, currency),
    ].join("\n");
  }

  if (/^(MUHTASARI|SUMMARY)$/i.test(message)) {
    const result = await admin.rpc("whatsapp_manager_summary", {
      p_sender_hash: senderHash,
    });
    if (result.error) throw new Error("whatsapp_summary_failed");
    const summary = result.data || {};
    const lines = [
      "MUHTASARI WA " + String(summary.shop_name || operator.shop_name).toUpperCase(),
      "Bidhaa zote: " + summary.products_total,
      "Bidhaa zinazopatikana: " + summary.products_available,
      "Oda zote: " + summary.orders_total,
      "Oda zinazosubiri: " + summary.orders_pending,
      "Oda za leo: " + summary.orders_today,
    ];

    // Stock visibility follows the operator's assigned locations. Staff never
    // receive a shop-wide stock total unless the database grants that scope.
    const stockResult = await admin.rpc("whatsapp_inventory_summary", {
      p_sender_hash: senderHash,
    });
    if (!stockResult.error) {
      const stock = stockResult.data || {};
      lines.push(
        "",
        "STOCK",
        "Bidhaa zinazofuatiliwa: " + Number(stock.tracked_products || 0),
        "Iliyopo: " + Number(stock.on_hand || 0),
        "Imehifadhiwa kwa oda: " + Number(stock.reserved || 0),
        "Inayopatikana: " + Number(stock.available || 0),
        "Stock ndogo: " + Number(stock.low_stock || 0),
        "Imeisha: " + Number(stock.out_of_stock || 0),
      );
    } else if ((stockResult.error.message || "").includes("Staff location access not assigned")) {
      lines.push("", "STOCK: Mmiliki hajakupa ruhusa ya eneo la stock.");
    } else {
      throw new Error("whatsapp_inventory_summary_failed");
    }

    // Financial/order values are restricted to owners and managers. Paid
    // totals come from paid orders only; pending/unpaid values stay separate.
    if (["owner", "manager"].includes(String(operator.operator_role || "").toLowerCase())) {
      const reportResult = await admin.rpc("whatsapp_manager_business_report", {
        p_sender_hash: senderHash,
      });
      if (reportResult.error) throw new Error("whatsapp_summary_business_report_failed");
      const report = reportResult.data || {};
      lines.push(
        "",
        "BIASHARA · SIKU 7",
        "Oda zilizothibitishwa: " + Number(report.orders_confirmed || 0),
        "Oda zilizokamilika: " + Number(report.orders_completed || 0),
        "Thamani ya oda zilizokamilika: " + money(report.fulfilled_sales_value, currency),
        "Deni la wateja lililobaki: " + money(report.credit_outstanding, currency),
      );
    }
    return lines.join("\n");
  }

  if (/^(BIDHAA|PRODUCTS)$/i.test(message)) {
    const result = await admin.rpc("whatsapp_manager_products", {
      p_sender_hash: senderHash,
    });
    if (result.error) throw new Error("whatsapp_products_failed");
    const products = Array.isArray(result.data) ? result.data : [];
    if (products.length === 0) return "Bado hujaongeza bidhaa kwenye duka lako.";
    return "BIDHAA ZA KARIBUNI\n" + products.map((product: any, index: number) =>
      String(index + 1) + ". " + product.name + " — " + money(product.price, currency) +
      (product.available ? " · Inapatikana" : " · Haipatikani")
    ).join("\n");
  }

  if (/^DELIVERY\s+RIPOTI$/i.test(message)) {
    const result = await admin.rpc("whatsapp_manager_delivery_snapshot", { p_sender_hash: senderHash });
    if (result.error) {
      if ((result.error.message || "").includes("Permission denied")) return "Ripoti ya delivery inapatikana kwa mmiliki au meneja pekee.";
      throw new Error("whatsapp_manager_delivery_snapshot_failed");
    }
    const r = result.data || {};
    const exceptions = Array.isArray(r.recent_exceptions) ? r.recent_exceptions : [];
    return [
      "RIPOTI YA DELIVERY",
      "Jumla ya delivery zilizoanzishwa: " + (r.total || 0),
      "Zinaandaliwa: " + (r.preparing || 0),
      "Tayari kuchukuliwa: " + (r.ready_for_pickup || 0),
      "Zimekabidhiwa courier: " + (r.assigned || 0),
      "Zinasubiri courier akubali: " + (r.awaiting_acceptance || 0),
      "Zimechukuliwa: " + (r.picked_up || 0),
      "Zipo njiani: " + (r.in_transit || 0),
      "Zimefikishwa: " + (r.delivered || 0),
      "Zimeshindwa: " + (r.failed || 0),
      "Zimerudishwa: " + (r.returned || 0),
      "Zilizozidi saa 24 bila hatua: " + (r.overdue || 0),
      exceptions.length ? "\nMATATIZO YA KARIBUNI\n" + exceptions.map((x:any) => x.reference + " · " + x.status + (x.courier ? " · " + x.courier : "")).join("\n") : ""
    ].filter(Boolean).join("\n");
  }

  if (/^DELIVERY$/i.test(message)) {
    return [
      "USIMAMIZI WA DELIVERY",
      "Tuma: DELIVERY REJEA | HATUA | JINA LA COURIER | SIMU",
      "Hatua: preparing, ready_for_pickup, assigned, picked_up, in_transit, delivered, failed, returned",
      "Mfano: DELIVERY KD-12345 | preparing",
      "Kwa kumkabidhi courier: DELIVERY KD-12345 | assigned | Juma | 255712345678",
      "Mabadiliko yanahitaji msimbo wa uthibitisho wa mara moja."
    ].join("\n");
  }

  const deliveryMatch = message.match(/^DELIVERY\s+([A-Z0-9_-]{3,80})\s*\|\s*(preparing|ready_for_pickup|assigned|picked_up|in_transit|delivered|failed|returned)(?:\s*\|\s*([^|]{2,100}?))?(?:\s*\|\s*([+0-9() .-]{8,20}))?$/i);
  if (deliveryMatch) {
    const status = deliveryMatch[2].toLowerCase();
    const courierName = deliveryMatch[3]?.trim() || null;
    const courierPhone = deliveryMatch[4]?.trim() || null;
    const confirmationCode = randomNumericCode(8);
    const confirmationHash = await sha256(confirmationCode);
    const normalizedCourierPhone = courierPhone ? courierPhone.replace(/\D/g, "") : "";
    const courierSenderHash = status === "assigned" && normalizedCourierPhone
      ? await hmac(senderHashSecret, normalizedCourierPhone)
      : null;
    const result = await admin.rpc("whatsapp_manager_prepare_fulfillment_v2", {
      p_sender_hash: senderHash,p_order_reference: deliveryMatch[1],p_new_status: status,
      p_courier_name: courierName,p_courier_phone: courierPhone,
      p_courier_sender_hash: courierSenderHash,p_confirmation_hash: confirmationHash,
    });
    if (result.error) {
      const detail = result.error.message || "";
      if (detail.includes("Order not found")) return "Sijapata oda hiyo kwenye duka lako.";
      if (detail.includes("transition not allowed")) return "Hatua hiyo hairuhusiwi kutoka hali ya sasa ya delivery.";
      if (detail.includes("Courier name required")) return "Taja jina la courier. Mfano: DELIVERY KD-12345 | assigned | Juma | 255712345678";
      if (detail.includes("Courier must register")) return "Courier lazima ajisajili kwanza kupitia WhatsApp ya duka: COURIER JIUNGE | Jina | Eneo | Aina ya chombo.";
      if (detail.includes("Permission denied")) return "Mmiliki au meneja pekee ndiye anayeweza kusimamia delivery.";
      return "Taarifa za delivery si sahihi. Tuma DELIVERY kuona muundo.";
    }
    const draft = result.data || {};
    return [
      "THIBITISHA MABADILIKO YA DELIVERY",
      "Oda: " + draft.order_reference,
      "Hali ya sasa: " + draft.old_status,
      "Hali mpya: " + draft.new_status,
      draft.courier_name ? "Courier: " + draft.courier_name : "",
      "",
      "Tuma THIBITISHA " + confirmationCode + " kutekeleza.",
      "Msimbo unaisha ndani ya dakika 5. Tuma GHAIRI " + confirmationCode + " kuacha."
    ].filter(Boolean).join("\n");
  }

  const partialDispatchMatch = message.match(/^TUMA\s+ODA\s+([A-Za-z0-9_-]{3,80})\s*\|\s*([0-9]{1,2})\s*\|\s*([1-9][0-9]{0,8})(?:\s*\|\s*(.{1,300}))?$/i);
  if (partialDispatchMatch) {
    const orderReference = partialDispatchMatch[1];
    const itemNumber = Number(partialDispatchMatch[2]);
    const quantity = Number(partialDispatchMatch[3]);
    if (!Number.isSafeInteger(itemNumber) || itemNumber < 1 ||
        !Number.isSafeInteger(quantity) || quantity < 1 || quantity > 1000000000) {
      return "Muundo si sahihi. Mfano: TUMA ODA KD-12345 | 1 | 2";
    }
    const progress = await admin.rpc("whatsapp_manager_fulfillment_progress", {
      p_sender_hash: senderHash,
      p_order_reference: orderReference,
    });
    if (progress.error) {
      const detail = String(progress.error.message || "");
      if (detail.includes("Permission denied")) return "Mmiliki au meneja pekee ndiye anayeweza kutuma bidhaa.";
      if (detail.includes("not found") || detail.includes("ambiguous")) return "Sijaipata oda hiyo. Angalia rejea ya oda.";
      throw new Error("whatsapp_partial_dispatch_progress_failed");
    }
    const snapshot = progress.data || {};
    if (String(snapshot.status || "") !== "confirmed") {
      return "Oda lazima iwe imethibitishwa kabla ya kutuma bidhaa kwa awamu.";
    }
    const items = Array.isArray(snapshot.items) ? snapshot.items : [];
    const selected = items[itemNumber - 1];
    if (!selected) return "Namba ya bidhaa haipo. Tuma UTIMIZAJI ODA " + orderReference + " kuona orodha.";
    if (!selected.inventory_tracked) return "Bidhaa hii haifuatiliwi kwa stock; haiwezi kutumwa kupitia dispatch ya stock.";
    const remaining = Number(selected.quantity_remaining || 0);
    if (quantity > remaining) return "Kiasi kimezidi kilichobaki. Kiasi kinachoweza kutumwa: " + remaining + ".";
    const confirmationCode = randomNumericCode(8);
    const confirmationHash = await sha256(confirmationCode);
    const prepared = await admin.rpc("whatsapp_manager_prepare_partial_dispatch", {
      p_sender_hash: senderHash,
      p_order_reference: orderReference,
      p_items: [{
        order_item_id: selected.order_item_id,
        quantity_dispatched: quantity,
        quantity_damaged: 0,
        quantity_lost: 0,
      }],
      p_note: partialDispatchMatch[4] || null,
      p_confirmation_hash: confirmationHash,
    });
    if (prepared.error) {
      const detail = String(prepared.error.message || "");
      if (detail.includes("Permission denied")) return "Mmiliki au meneja pekee ndiye anayeweza kutuma bidhaa.";
      if (detail.includes("not found") || detail.includes("Confirmed order")) return "Oda haipo au haijathibitishwa.";
      if (detail.includes("good units only")) return "Kwa sasa amri hii inaruhusu bidhaa nzuri tu. Rekodi uharibifu au upotevu kupitia utaratibu wa exception.";
      throw new Error("whatsapp_partial_dispatch_prepare_failed");
    }
    return [
      "THIBITISHA UTUMAJI WA BIDHAA",
      "Oda: " + snapshot.order_reference,
      "Bidhaa: " + [selected.product_name, selected.variant_name].filter(Boolean).join(" / "),
      "Kiasi cha kutuma: " + quantity,
      "Kiasi kitakachobaki: " + (remaining - quantity),
      partialDispatchMatch[4] ? "Maelezo: " + partialDispatchMatch[4] : "",
      "",
      "Tuma THIBITISHA " + confirmationCode + " kutekeleza.",
      "Msimbo unaisha ndani ya dakika 5. Tuma GHAIRI " + confirmationCode + " kuacha.",
    ].filter(Boolean).join("\n");
  }

  const fulfillmentProgressMatch = message.match(/^(?:UTIMIZAJI|FULFILLMENT|DISPATCH\s+PROGRESS)\s+ODA\s+([A-Za-z0-9_-]{3,80})$/i);
  if (fulfillmentProgressMatch) {
    const result = await admin.rpc("whatsapp_manager_fulfillment_progress", {
      p_sender_hash: senderHash,
      p_order_reference: fulfillmentProgressMatch[1],
    });
    if (result.error) {
      const detail = String(result.error.message || "");
      if (detail.includes("Permission denied")) return "Huduma hii inapatikana kwa mmiliki au meneja pekee.";
      if (detail.includes("not found") || detail.includes("ambiguous")) return "Sijaipata oda hiyo. Hakikisha umetuma rejea sahihi ya oda.";
      throw new Error("whatsapp_fulfillment_progress_failed");
    }
    const snapshot = result.data || {};
    const items = Array.isArray(snapshot.items) ? snapshot.items : [];
    if (!items.length) return "Oda " + snapshot.order_reference + " haina bidhaa zilizoorodheshwa.";
    const rows = items.map((item: any, index: number) => {
      const name = [item.product_name, item.variant_name].filter(Boolean).join(" / ");
      return (index + 1) + ". " + name + ": oda " + Number(item.quantity_ordered || 0) +
        ", imetumwa " + Number(item.quantity_dispatched || 0) +
        ", imeharibika " + Number(item.quantity_damaged || 0) +
        ", imepotea " + Number(item.quantity_lost || 0) +
        ", imebaki " + Number(item.quantity_remaining || 0) +
        (item.inventory_tracked ? "" : " (haifuatiliwi kwa stock)");
    });
    return [
      "UTIMIZAJI WA ODA " + snapshot.order_reference,
      "Hali: " + statusText(String(snapshot.status || "")),
      "Jumla: oda " + Number(snapshot.quantity_ordered || 0) +
        " · imetumwa " + Number(snapshot.quantity_dispatched || 0) +
        " · imeharibika " + Number(snapshot.quantity_damaged || 0) +
        " · imepotea " + Number(snapshot.quantity_lost || 0),
      "",
      ...rows,
      "",
      "Taarifa hii ni ya ufuatiliaji tu; haipokei wala kuthibitisha malipo ya mteja.",
    ].join("\n");
  }

  if (/^(ODA|ODA ZANGU|ORDERS)$/i.test(message)) {
    const result = await admin.rpc("whatsapp_manager_orders", {
      p_sender_hash: senderHash,
    });
    if (result.error) throw new Error("whatsapp_orders_failed");
    const orders = Array.isArray(result.data) ? result.data : [];
    if (orders.length === 0) return "Bado hakuna oda zilizopokelewa.";
    return "ODA ZA KARIBUNI\n" + orders.map((order: any) =>
      order.reference + " · " + statusText(order.status) +
      " · " + money(order.total, order.currency)
    ).join("\n");
  }

  if (/^DENI$/i.test(message)) {
    const result = await admin.rpc("whatsapp_customer_credit_summary", { p_sender_hash: senderHash });
    if (result.error) throw new Error("whatsapp_customer_credit_summary_failed");
    const rows = Array.isArray(result.data) ? result.data : [];
    if (rows.length === 0) return "Hakuna deni lililobaki kwa sasa.";
    return "MADENI YA WATEJA\n" + rows.map((item: any, index: number) =>
      String(index + 1) + ". " + item.customer_name + " — " + money(item.outstanding, item.currency)
    ).join("\n");
  }

  const creditAddMatch = message.match(/^DENI\s+ONGEZA\s+(.{2,100}?)\s*\|\s*([+0-9() .-]{8,20})\s*\|\s*([A-Za-z0-9_-]{3,80})\s*\|\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)$/i);
  if (creditAddMatch) {
    if (!senderHashSecret) throw new Error("whatsapp_sender_hash_secret_missing");
    const customerName = creditAddMatch[1].trim();
    const customerPhone = creditAddMatch[2].trim();
    const normalizedPhone = customerPhone.replace(/\D/g, "");
    const amount = Number(creditAddMatch[4].replace(/,/g, ""));
    if (!Number.isSafeInteger(amount) || amount <= 0 || normalizedPhone.length < 8 || normalizedPhone.length > 15) {
      return "Taarifa za deni si sahihi. Mfano: DENI ONGEZA Asha | 255712345678 | KD-12345 | 20000";
    }
    const phoneHash = await hmac(senderHashSecret, "customer-credit:" + normalizedPhone);
    const result = await admin.rpc("whatsapp_customer_credit_add", {
      p_sender_hash: senderHash, p_customer_phone_hash: phoneHash, p_customer_phone: customerPhone,
      p_customer_name: customerName, p_order_reference: creditAddMatch[3], p_amount: amount,
      p_request_id: await whatsappMessageRequestId(senderHash,idempotencyKey,"customer-credit-add"), p_note: "Mkopo wa oda " + creditAddMatch[3],
    });
    if (result.error) {
      const detail = result.error.message || "";
      if (detail.includes("Customer phone does not match")) return "Namba ya simu haifanani na namba iliyotumika kuweka oda hiyo.";
      if (detail.includes("Paid order")) return "Oda hii tayari imelipwa; haiwezi kugeuzwa kuwa deni.";
      if (detail.includes("Cancelled order")) return "Oda iliyoghairiwa haiwezi kuingizwa kwenye deni.";
      if (detail.includes("Order not found")) return "Sijapata rejea hiyo ya oda kwenye duka lako.";
      if (detail.includes("Credit exceeds")) return "Deni haliwezi kuzidi jumla ya oda.";
      if (detail.includes("Order is not confirmed or completed")) return "Oda lazima iwe imethibitishwa au imekamilika kabla ya kusajili deni.";
      if (detail.includes("Order payment is not unpaid")) return "Oda hii ina hali nyingine ya malipo; hakikisha haijaanzishwa au kuthibitishwa malipo kabla ya kuisajili kama deni.";
      if (detail.includes("Permission denied")) return "Mmiliki au meneja pekee ndiye anayeweza kusajili deni.";
      throw new Error("whatsapp_customer_credit_add_failed");
    }
    if (result.data?.duplicate) return "Deni la oda hii tayari limesajiliwa.";
    return "DENI LIMEHIFADHIWA\nMteja: " + result.data.customer_name +
      "\nRejea: " + result.data.order_reference +
      "\nDeni lote: " + money(result.data.balance, result.data.currency);
  }

  if (/^(MAENEO STOCK|STOCK LOCATIONS|LOCATIONS)$/i.test(message)) {
    const result = await admin.rpc("whatsapp_inventory_locations", {
      p_sender_hash: senderHash,
    });
    if (result.error) {
      const detail = result.error.message || "";
      if (detail.includes("Permission denied")) return "Huna ruhusa ya kuona maeneo ya stock.";
      throw new Error("whatsapp_inventory_locations_failed");
    }
    const locations = Array.isArray(result.data) ? result.data : [];
    if (!locations.length) return "Hakuna eneo hai la stock ulilopewa ruhusa ya kuona.";
    return "MAENEO YA STOCK\n" + locations.map((item: any, index: number) =>
      String(index + 1) + ". " + item.location_name + " (" + item.location_type + ")" +
      "\n   On-hand: " + item.on_hand + " · Reserved: " + item.reserved +
      " · Blocked: " + item.blocked + " · Available: " + item.available
    ).join("\n");
  }

  const stockLocationMatch = message.match(/^STOCK\s+(?:ENEO|AT|LOCATION)\s+(.{2,100})$/i);
  if (stockLocationMatch) {
    const locationName = stockLocationMatch[1].trim();
    const result = await admin.rpc("whatsapp_inventory_products_at_location", {
      p_sender_hash: senderHash,
      p_location_name: locationName,
    });
    if (result.error) {
      const detail = result.error.message || "";
      if (detail.includes("not found") || detail.includes("assigned")) return "Sijaona eneo hilo au huna ruhusa ya kuliona. Tuma MAENEO STOCK kuona maeneo unayoruhusiwa.";
      if (detail.includes("Permission denied")) return "Huna ruhusa ya kuona stock ya eneo hilo.";
      throw new Error("whatsapp_inventory_location_stock_failed");
    }
    const products = Array.isArray(result.data) ? result.data : [];
    if (!products.length) return "Hakuna bidhaa zilizowekewa ufuatiliaji wa stock katika " + locationName + ".";
    return "STOCK · " + locationName + "\n" + products.map((item: any, index: number) =>
      String(index + 1) + ". " + item.product_name +
      " · Iliyopo: " + item.on_hand +
      " · Iliyohifadhiwa: " + item.reserved +
      " · Imezuiwa: " + item.blocked +
      " · Inayopatikana: " + item.available +
      (item.low_stock ? " · STOCK NDOGO" : "")
    ).join("\n");
  }

  if (/^(STOCK|HIFADHI|STOCK YANGU)$/i.test(message)) {
    const result = await admin.rpc("whatsapp_inventory_products", {
      p_sender_hash: senderHash,
    });
    if (result.error) {
      const detail = result.error.message || "";
      if (detail.includes("Permission denied")) return "Huna ruhusa ya kuona stock ya duka hili.";
      throw new Error("whatsapp_inventory_products_failed");
    }
    const products = Array.isArray(result.data) ? result.data : [];
    if (products.length === 0) {
      return "Bado hakuna bidhaa zilizowekewa ufuatiliaji wa stock. Tuma MAENEO STOCK kuona maeneo, kisha WEKA STOCK jina | kiasi | eneo.";
    }
    return "STOCK YA DUKA · JUMLA YA MAENEO\n" + products.map((item: any, index: number) =>
      String(index + 1) + ". " + item.product_name +
      " · Iliyopo: " + item.on_hand +
      " · Iliyohifadhiwa: " + item.reserved +
      " · Inayopatikana: " + item.available +
      (item.low_stock ? " · STOCK NDOGO" : "")
    ).join("\n");
  }

  const variantStockMatch = message.match(/^(WEKA|ONGEZA|PUNGUZA)\s+VARIANT\s+STOCK\s+(.{1,150}?)\s*\|\s*(.{1,150}?)\s*\|\s*([0-9][0-9,]*)\s*\|\s*(.{2,100})$/i);
  if (variantStockMatch) {
    const action = variantStockMatch[1].toUpperCase();
    const productName = variantStockMatch[2].trim();
    const variantName = variantStockMatch[3].trim();
    const quantity = Number(variantStockMatch[4].replace(/,/g, ""));
    const locationName = variantStockMatch[5].trim();
    if (!Number.isSafeInteger(quantity) || quantity < 0 || quantity > 1000000000 ||
        (action !== "WEKA" && quantity < 1)) {
      return "Kiasi si sahihi. Mfano: WEKA VARIANT STOCK Shati | Blue M | 12 | Ghala Kuu";
    }
    const result = await admin.schema("private").rpc("whatsapp_inventory_update_variant_stock_at_location", {
      p_sender_hash: senderHash,
      p_product_name: productName,
      p_variant_name: variantName,
      p_location_name: locationName,
      p_action: action === "WEKA" ? "set" : action === "ONGEZA" ? "add" : "subtract",
      p_quantity: quantity,
      p_request_id: await whatsappMessageRequestId(senderHash,idempotencyKey,"variant-stock-update"),
      p_note: "WhatsApp merchant variant stock update",
    });
    if (result.error) {
      const detail = result.error.message || "";
      if (detail.includes("Product not found")) return "Sijapata bidhaa hiyo. Tuma BIDHAA kuona majina sahihi.";
      if (detail.includes("variant not found")) return "Sijapata variant hiyo hai. Hakiki jina lake kwenye chaguo za bidhaa.";
      if (detail.includes("location") && (detail.includes("not found") || detail.includes("assigned"))) return "Eneo halipo au huna ruhusa ya kulisimamia. Tuma MAENEO STOCK kuona maeneo yako.";
      if (detail.includes("ambiguous")) return "Kuna bidhaa, variant au eneo zaidi ya moja lenye jina hilo. Tumia jina la kipekee.";
      if (detail.includes("Permission denied") || detail.includes("not assigned")) return "Huna ruhusa ya kubadilisha stock katika eneo hilo.";
      if (detail.includes("reserved") || detail.includes("blocked")) return "Huwezi kupunguza stock chini ya kiasi kilichohifadhiwa au kilichozuiwa.";
      throw new Error("whatsapp_variant_inventory_update_failed");
    }
    const stock = result.data || {};
    if (stock.duplicate) return "Ombi hili la stock ya variant tayari lilishughulikiwa.";
    return "STOCK YA VARIANT IMEBORESHWA ✓\n" +
      (stock.product_name || productName) + " · " + (stock.variant_name || variantName) +
      "\nEneo: " + (stock.location || locationName) +
      "\nIliyopo: " + stock.on_hand +
      "\nIliyohifadhiwa: " + stock.reserved +
      "\nImezuiwa: " + stock.blocked +
      "\nInayopatikana: " + stock.available;
  }

  const variantStockReportMatch = message.match(/^STOCK\s+VARIANTS?(?:\s+(?:ENEO|AT|LOCATION)\s+(.{2,100}))?$/i);
  if (variantStockReportMatch) {
    const result = await admin.schema("private").rpc("whatsapp_inventory_variant_products", {
      p_sender_hash: senderHash,
      p_location_name: variantStockReportMatch[1]?.trim() || null,
    });
    if (result.error) {
      const detail = result.error.message || "";
      if (detail.includes("Permission denied") || detail.includes("not assigned")) return "Huna ruhusa ya kuona stock ya variants katika eneo hilo.";
      if (detail.includes("location") && detail.includes("not found")) return "Eneo halipo. Tuma MAENEO STOCK kuona maeneo yako.";
      throw new Error("whatsapp_variant_inventory_report_failed");
    }
    const rows = Array.isArray(result.data) ? result.data : [];
    if (!rows.length) return "Bado hakuna variants zenye ufuatiliaji wa stock. Tumia WEKA VARIANT STOCK bidhaa | variant | kiasi | eneo.";
    return "STOCK YA VARIANTS\n" + rows.slice(0, 30).map((item: any, index: number) =>
      String(index + 1) + ". " + item.product_name + " · " + item.variant_name +
      "\n   Iliyopo: " + item.on_hand + " · Imehifadhiwa: " + item.reserved +
      " · Inayopatikana: " + item.available +
      (item.low_stock ? " · STOCK NDOGO" : "")
    ).join("\n");
  }

  const stockMatch = message.match(/^(WEKA|ONGEZA|PUNGUZA)\s+STOCK\s+(.{1,150}?)\s*\|\s*([0-9][0-9,]*)\s*\|\s*(.{2,100})$/i);
  if (stockMatch) {
    const action = stockMatch[1].toUpperCase();
    const productName = stockMatch[2].trim();
    const quantity = Number(stockMatch[3].replace(/,/g, ""));
    const locationName = stockMatch[4].trim();
    if (!Number.isSafeInteger(quantity) || quantity < 0 || quantity > 1000000000 ||
        (action !== "WEKA" && quantity < 1)) {
      return "Kiasi cha stock si sahihi. Mfano: WEKA STOCK Sukari 1kg | 50 | Ghala Kuu";
    }

    const stockRequestId = await whatsappMessageRequestId(senderHash,idempotencyKey,"standard-stock-update");

    const result = action === "WEKA"
      ? await admin.rpc("whatsapp_inventory_set_stock_at_location", {
          p_sender_hash: senderHash,
          p_product_name: productName,
          p_location_name: locationName,
          p_quantity: quantity,
          p_request_id: stockRequestId,
          p_note: "WhatsApp merchant stock update",
        })
      : await admin.rpc("whatsapp_inventory_adjust_stock_at_location", {
          p_sender_hash: senderHash,
          p_product_name: productName,
          p_location_name: locationName,
          p_delta: action === "ONGEZA" ? quantity : -quantity,
          p_request_id: stockRequestId,
          p_note: "WhatsApp merchant stock adjustment",
        });

    if (result.error) {
      const detail = result.error.message || "";
      if (detail.includes("Product not found")) return "Sijapata bidhaa hiyo. Tuma BIDHAA kuona majina sahihi.";
      if (detail.includes("location") && (detail.includes("not found") || detail.includes("assigned"))) return "Eneo halipo au huna ruhusa ya kulisimamia. Tuma MAENEO STOCK kuona maeneo yako.";
      if (detail.includes("ambiguous")) return "Kuna bidhaa au eneo zaidi ya moja lenye jina hilo. Tumia jina la kipekee.";
      if (detail.includes("Permission denied") || detail.includes("not assigned")) return "Huna ruhusa ya kubadilisha stock katika eneo hilo.";
      if (detail.includes("reserved") || detail.includes("blocked")) return "Huwezi kupunguza stock chini ya kiasi kilichohifadhiwa au kilichozuiwa.";
      throw new Error("whatsapp_inventory_update_failed");
    }

    const stock = result.data || {};
    if (stock.duplicate) return "Ombi hili la stock tayari lilishughulikiwa.";
    return "STOCK IMEBORESHWA ✓\n" + (stock.product_name || productName) +
      "\nEneo: " + (stock.location || locationName) +
      "\nIliyopo: " + stock.on_hand +
      "\nIliyohifadhiwa: " + stock.reserved +
      "\nImezuiwa: " + stock.blocked +
      "\nInayopatikana: " + stock.available;
  }

  const legacyStockMatch = message.match(/^(WEKA|ONGEZA|PUNGUZA)\s+STOCK\s+(.{1,150}?)\s*\|\s*([0-9][0-9,]*)$/i);
  if (legacyStockMatch) {
    return "Tafadhali taja eneo la stock ili tusibadilishe ghala lisilokusudiwa.\nMfano: " +
      legacyStockMatch[1].toUpperCase() + " STOCK " + legacyStockMatch[2].trim() +
      " | " + legacyStockMatch[3] + " | Ghala Kuu\nTuma MAENEO STOCK kuona maeneo yako.";
  }

  const addMatch = message.match(/^(?:ONGEZA|ADD)\s+(.{1,150}?)\s*\|\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)$/i);
  if (addMatch) {
    const name = addMatch[1].trim();
    const price = Number(addMatch[2].replace(/,/g, ""));
    if (!Number.isFinite(price) || price <= 0) {
      return "Bei si sahihi. Mfano: ONGEZA Sukari 1kg | 3000";
    }
    const confirmationCode = randomNumericCode(8);
    const confirmationHash = await sha256(confirmationCode);
    const result = await admin.rpc("whatsapp_manager_prepare_add_product", {
      p_sender_hash: senderHash,
      p_name: name,
      p_price: price,
      p_confirmation_hash: confirmationHash,
    });
    if (result.error) {
      if ((result.error.message || "").includes("already exists")) {
        return "Bidhaa yenye jina hilo tayari ipo. Tumia jina tofauti.";
      }
      if ((result.error.message || "").includes("Permission denied")) {
        return "Huna ruhusa ya kuongeza bidhaa. Wasiliana na mmiliki wa duka.";
      }
      throw new Error("whatsapp_add_product_prepare_failed");
    }
    const draft = result.data;
    return [
      "THIBITISHA BIDHAA MPYA",
      "Duka: " + operator.shop_name,
      "Bidhaa: " + draft.name,
      "Bei: " + money(draft.price, currency),
      "",
      "Kama taarifa ni sahihi, tuma: THIBITISHA " + confirmationCode,
      "Msimbo huu hutumika mara moja na unaisha ndani ya dakika 5.",
      "Kutaka kuacha? Tuma GHAIRI " + confirmationCode,
    ].join("\n");
  }

  const priceMatch = message.match(/^(?:BEI|PRICE)\s+(.{1,150}?)\s*\|\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)$/i);
  if (priceMatch) {
    const productName = priceMatch[1].trim();
    const newPrice = Number(priceMatch[2].replace(/,/g, ""));
    if (!Number.isFinite(newPrice) || newPrice <= 0) {
      return "Bei mpya si sahihi. Mfano: BEI Sukari 1kg | 3500";
    }
    const confirmationCode = randomNumericCode(8);
    const confirmationHash = await sha256(confirmationCode);
    const result = await admin.rpc("whatsapp_manager_prepare_update_price", {
      p_sender_hash: senderHash,
      p_product_name: productName,
      p_new_price: newPrice,
      p_confirmation_hash: confirmationHash,
    });
    if (result.error) {
      const detail = result.error.message || "";
      if (detail.includes("Product not found")) return "Sijapata bidhaa hiyo. Tuma BIDHAA kuona majina sahihi.";
      if (detail.includes("ambiguous")) return "Kuna bidhaa zaidi ya moja zenye jina hilo. Tumia jina la kipekee la bidhaa.";
      if (detail.includes("Permission denied")) return "Huna ruhusa ya kubadilisha bei. Wasiliana na mmiliki wa duka.";
      throw new Error("whatsapp_update_price_prepare_failed");
    }
    const draft = result.data;
    return [
      "THIBITISHA MABADILIKO YA BEI",
      "Bidhaa: " + draft.product_name,
      "Bei ya sasa: " + money(draft.old_price, currency),
      "Bei mpya: " + money(draft.new_price, currency),
      "",
      "Kama taarifa ni sahihi, tuma: THIBITISHA " + confirmationCode,
      "Msimbo unaisha ndani ya dakika 5. Tuma GHAIRI " + confirmationCode + " kuacha.",
    ].join("\n");
  }

  const orderStatusMatch = message.match(/^(THIBITISHA|KAMILISHA|GHAIRI|CONFIRM|COMPLETE|CANCEL)\s+ODA\s+([A-Z0-9_-]{3,80})$/i);
  if (orderStatusMatch) {
    const verb = orderStatusMatch[1].toUpperCase();
    const newStatus = (verb === "THIBITISHA" || verb === "CONFIRM")
      ? "confirmed"
      : (verb === "KAMILISHA" || verb === "COMPLETE")
        ? "completed"
        : "cancelled";
    const confirmationCode = randomNumericCode(8);
    const confirmationHash = await sha256(confirmationCode);
    const result = await admin.rpc("whatsapp_manager_prepare_order_status", {
      p_sender_hash: senderHash,
      p_order_reference: orderStatusMatch[2],
      p_new_status: newStatus,
      p_confirmation_hash: confirmationHash,
    });
    if (result.error) {
      const detail = result.error.message || "";
      if (detail.includes("Order not found")) return "Sijapata oda hiyo kwenye duka lako. Tuma ODA kuona oda za karibuni.";
      if (detail.includes("transition not allowed")) return "Hali ya sasa ya oda hairuhusu mabadiliko hayo.";
      if (detail.includes("Permission denied")) return "Huna ruhusa ya kubadilisha hali ya oda.";
      throw new Error("whatsapp_order_status_prepare_failed");
    }
    const draft = result.data;
    return [
      "THIBITISHA MABADILIKO YA ODA",
      "Oda: " + draft.order_reference,
      "Hali ya sasa: " + statusText(draft.old_status),
      "Hali mpya: " + statusText(draft.new_status),
      "",
      "Tuma THIBITISHA " + confirmationCode + " kutekeleza.",
      "Msimbo unaisha ndani ya dakika 5. Tuma GHAIRI " + confirmationCode + " kuacha.",
    ].join("\n");
  }

  const confirmMatch = message.match(/^(?:THIBITISHA|CONFIRM)\s+([0-9]{8})$/i);
  if (confirmMatch) {
    const confirmationHash = await sha256(confirmMatch[1]);

    const addResult = await admin.rpc("whatsapp_manager_confirm_add_product", {
      p_sender_hash: senderHash,
      p_confirmation_hash: confirmationHash,
    });
    if (addResult.error) throw new Error("whatsapp_product_confirm_failed");
    if (addResult.data && addResult.data.success === true) {
      await triggerCatalogSync(operator.shop_id);
      return "Bidhaa imeongezwa.\n" + addResult.data.name + " — " + money(addResult.data.price, currency) +
        "\nTuma picha ya bidhaa hii sasa (JPG, PNG au WEBP, hadi 5 MB) ndani ya dakika 30. Unaweza pia kuruka hatua hii.";
    }
    const addReason = addResult.data && addResult.data.reason;
    if (addReason && addReason !== "confirmation_not_found") {
      if (addReason === "confirmation_expired") return "Muda wa uthibitisho umeisha. Anzisha ombi jipya.";
      if (addReason === "permission_denied") return "Ruhusa yako imeondolewa. Wasiliana na mmiliki wa duka.";
      if (addReason === "duplicate_product") return "Bidhaa yenye jina hilo tayari imeongezwa. Hakuna mabadiliko yaliyofanyika.";
      return "Ombi la kuongeza bidhaa halikuweza kutekelezwa.";
    }

    const priceResult = await admin.rpc("whatsapp_manager_confirm_update_price", {
      p_sender_hash: senderHash,
      p_confirmation_hash: confirmationHash,
    });
    if (priceResult.error) throw new Error("whatsapp_price_confirm_failed");
    if (priceResult.data && priceResult.data.success === true) {
      await triggerCatalogSync(operator.shop_id);
      return "Bei imebadilishwa.\n" + priceResult.data.product_name +
        "\nBei ya zamani: " + money(priceResult.data.old_price, currency) +
        "\nBei mpya: " + money(priceResult.data.new_price, currency) +
        "\nUsawazishaji wa katalogi umeanzishwa.";
    }
    const priceReason = priceResult.data && priceResult.data.reason;
    if (priceReason && priceReason !== "confirmation_not_found") {
      if (priceReason === "confirmation_expired") return "Muda wa uthibitisho umeisha. Anzisha ombi jipya.";
      if (priceReason === "permission_denied") return "Ruhusa yako imeondolewa. Wasiliana na mmiliki wa duka.";
      if (priceReason === "product_changed") return "Bidhaa imebadilishwa sehemu nyingine. Angalia bei ya sasa kisha anzisha ombi jipya.";
      return "Mabadiliko ya bei hayakutekelezwa.";
    }

    const partialDispatchResult = await admin.rpc("whatsapp_manager_confirm_partial_dispatch", {
      p_sender_hash: senderHash,
      p_confirmation_hash: confirmationHash,
    });
    if (partialDispatchResult.error) throw new Error("whatsapp_partial_dispatch_confirm_failed");
    if (partialDispatchResult.data?.success === true) {
      const dispatch = partialDispatchResult.data.dispatch || {};
      return "BIDHAA IMETUMWA\nOda: " + partialDispatchResult.data.order_reference +
        "\nKiasi kilichotumwa: " + Number(dispatch.quantity_committed || 0) +
        "\nStock imepunguzwa kwa kiasi kilichotumwa pekee. Tuma UTIMIZAJI ODA " +
        partialDispatchResult.data.order_reference + " kuona maendeleo.";
    }
    if (partialDispatchResult.data?.reason === "confirmation_expired") return "Muda wa uthibitisho umeisha. Anzisha ombi jipya.";
    if (partialDispatchResult.data?.reason === "permission_denied") return "Ruhusa yako imeondolewa. Wasiliana na mmiliki wa duka.";

    const fulfillmentResult = await admin.rpc("whatsapp_manager_confirm_fulfillment", {
      p_sender_hash: senderHash,
      p_confirmation_hash: confirmationHash,
    });
    if (fulfillmentResult.error) throw new Error("whatsapp_fulfillment_confirm_failed");
    if (fulfillmentResult.data && fulfillmentResult.data.success === true) {
      return "DELIVERY IMESASISHWA\nOda: " + fulfillmentResult.data.order_reference +
        "\nHali: " + fulfillmentResult.data.old_status + " → " + fulfillmentResult.data.new_status +
        (fulfillmentResult.data.courier_name ? "\nCourier: " + fulfillmentResult.data.courier_name : "");
    }
    const fulfillmentReason = fulfillmentResult.data && fulfillmentResult.data.reason;
    if (fulfillmentReason === "confirmation_expired") return "Muda wa uthibitisho umeisha. Anzisha ombi jipya.";
    if (fulfillmentReason === "permission_denied") return "Ruhusa yako imeondolewa. Wasiliana na mmiliki wa duka.";
    if (fulfillmentReason === "fulfillment_changed") return "Hali ya delivery imebadilishwa sehemu nyingine. Angalia hali ya sasa.";
    if (fulfillmentReason === "order_not_fulfillable") return "Oda lazima iwe imethibitishwa au imekamilika kabla ya delivery.";

    const shopProfileResult = await admin.rpc("whatsapp_manager_confirm_shop_profile", {
      p_sender_hash: senderHash,p_confirmation_hash: confirmationHash,
    });
    if (shopProfileResult.error) throw new Error("whatsapp_shop_profile_confirm_failed");
    if (shopProfileResult.data?.success === true) {
      return "TAARIFA ZA DUKA ZIMESASISHWA\nSehemu: " + shopProfileResult.data.field +
        "\nThamani mpya: " + (shopProfileResult.data.new_value || "Haijawekwa");
    }
    const shopProfileReason = shopProfileResult.data?.reason;
    if (shopProfileReason === "confirmation_expired") return "Muda wa uthibitisho umeisha. Anzisha ombi jipya.";
    if (shopProfileReason === "permission_denied") return "Ruhusa yako imeondolewa. Wasiliana na mmiliki wa duka.";

    const availabilityResult = await admin.rpc("whatsapp_manager_confirm_product_availability", {
      p_sender_hash:senderHash,p_confirmation_hash:confirmationHash,
    });
    if (availabilityResult.error) throw new Error("whatsapp_product_availability_confirm_failed");
    if (availabilityResult.data?.success === true) {
      await triggerCatalogSync(operator.shop_id);
      return "UPATIKANAJI WA BIDHAA UMEBADILISHWA\nBidhaa: " + availabilityResult.data.product_name +
        "\nHali: " + (availabilityResult.data.new_available ? "INAPATIKANA" : "IMEFICHWA KWA WATEJA") +
        "\nUsawazishaji wa katalogi umeanzishwa.";
    }
    const availabilityReason = availabilityResult.data?.reason;
    if (availabilityReason === "confirmation_expired") return "Muda wa uthibitisho umeisha. Anzisha ombi jipya.";
    if (availabilityReason === "permission_denied") return "Ruhusa yako imeondolewa. Wasiliana na mmiliki wa duka.";
    if (availabilityReason === "product_changed") return "Hali ya bidhaa imebadilishwa sehemu nyingine. Tuma BIDHAA kuangalia hali ya sasa.";

    const operatorRevokeResult = await admin.rpc("whatsapp_manager_confirm_operator_revoke", {
      p_sender_hash:senderHash,p_confirmation_hash:confirmationHash,
    });
    if (operatorRevokeResult.error) throw new Error("whatsapp_operator_revoke_confirm_failed");
    if (operatorRevokeResult.data?.success === true) {
      return "Ruhusa ya " + String(operatorRevokeResult.data.display_name || "mfanyakazi") +
        " imeondolewa. Namba hiyo haiwezi tena kusimamia duka.";
    }
    const operatorRevokeReason = operatorRevokeResult.data?.reason;
    if (operatorRevokeReason === "confirmation_expired") return "Muda wa uthibitisho umeisha. Anzisha ombi jipya.";
    if (operatorRevokeReason === "permission_denied") return "Ruhusa yako imeondolewa. Wasiliana na mmiliki wa duka.";
    if (operatorRevokeReason === "operator_changed") return "Ruhusa ya mfanyakazi huyo imebadilika tayari.";

    const categoryResult = await admin.rpc("whatsapp_manager_confirm_product_category", {
      p_sender_hash:senderHash,p_confirmation_hash:confirmationHash,
    });
    if (categoryResult.error) throw new Error("whatsapp_product_category_confirm_failed");
    if (categoryResult.data?.success === true) {
      await triggerCatalogSync(operator.shop_id);
      return "KUNDI LA BIDHAA LIMEBADILISHWA\n" + categoryResult.data.product_name +
        " → " + categoryResult.data.category_name + ". Usawazishaji wa katalogi umeanzishwa.";
    }
    const categoryReason = categoryResult.data?.reason;
    if (categoryReason === "confirmation_expired") return "Muda wa uthibitisho umeisha. Anzisha ombi jipya.";
    if (categoryReason === "permission_denied") return "Ruhusa yako imeondolewa. Wasiliana na mmiliki wa duka.";
    if (categoryReason === "product_changed" || categoryReason === "category_changed") return "Bidhaa au kundi limebadilishwa sehemu nyingine. Angalia taarifa za sasa kisha jaribu tena.";

    const orderResult = await admin.rpc("whatsapp_manager_confirm_order_status", {
      p_sender_hash: senderHash,
      p_confirmation_hash: confirmationHash,
    });
    if (orderResult.error) throw new Error("whatsapp_order_confirm_failed");
    if (orderResult.data && orderResult.data.success === true) {
      return "Hali ya oda imebadilishwa.\n" + orderResult.data.order_reference +
        "\n" + statusText(orderResult.data.old_status) + " → " + statusText(orderResult.data.new_status);
    }
    const orderReason = orderResult.data && orderResult.data.reason;
    if (orderReason === "confirmation_expired") return "Muda wa uthibitisho umeisha. Anzisha ombi jipya.";
    if (orderReason === "permission_denied") return "Ruhusa yako imeondolewa. Wasiliana na mmiliki wa duka.";
    if (orderReason === "order_changed") return "Hali ya oda imebadilishwa sehemu nyingine. Tuma ODA kuona hali ya sasa.";
    if (orderReason === "order_not_found") return "Oda hiyo haipatikani tena.";
    return "Msimbo si sahihi, umetumika au umeisha muda wake.";
  }

  const cancelMatch = message.match(/^(?:GHAIRI|CANCEL)\s+([0-9]{8})$/i);
  if (cancelMatch) {
    const confirmationHash = await sha256(cancelMatch[1]);
    const result = await admin.rpc("whatsapp_manager_cancel_action", {
      p_sender_hash: senderHash,
      p_confirmation_hash: confirmationHash,
    });
    if (result.error) throw new Error("whatsapp_cancel_failed");
    return result.data === true
      ? "Ombi limeghairiwa. Hakuna mabadiliko yaliyofanyika."
      : "Msimbo haupo au tayari ulitumika.";
  }

  return "Sijaelewa amri hiyo. Tuma MENYU kuona huduma. Mifano: ONGEZA Sukari 1kg | 3000 au BEI Sukari 1kg | 3500.";
}

Deno.serve(async (req: Request) => {
  if (req.method === "GET") {
    const url = new URL(req.url);
    const mode = url.searchParams.get("hub.mode");
    const token = url.searchParams.get("hub.verify_token");
    const challenge = url.searchParams.get("hub.challenge");
    if (
      !verifyToken ||
      mode !== "subscribe" ||
      !token ||
      !challenge ||
      !timingSafeEqual(token, verifyToken)
    ) {
      return new Response("Forbidden", { status: 403 });
    }
    return new Response(challenge, {
      status: 200,
      headers: { "Content-Type": "text/plain; charset=utf-8" },
    });
  }

  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed." }, 405);
  }

  if (!appSecret || !senderHashSecret) {
    return jsonResponse({ error: "WhatsApp webhook is not configured." }, 503);
  }

  const workerToken = req.headers.get("x-khan-worker-token");
  if (workerToken) {
    const workerSecretResult = await admin.rpc("whatsapp_webhook_worker_secret");
    const workerSecret = typeof workerSecretResult.data === "string" ? workerSecretResult.data : "";
    if (workerSecretResult.error || !workerSecret || !timingSafeEqual(workerToken, workerSecret)) {
      return jsonResponse({ error: "Forbidden." }, 403);
    }
    const claimed = await admin.rpc("whatsapp_claim_webhook_payloads", { p_limit: 5 });
    if (claimed.error) {
      console.error("WhatsApp webhook queue claim failed:", claimed.error.message);
      return jsonResponse({ error: "Queue unavailable." }, 503);
    }
    const rows = Array.isArray(claimed.data) ? claimed.data : [];
    let completed = 0;
    let retrying = 0;
    for (const row of rows) {
      try {
        const replayBody = JSON.stringify(row.payload);
        const replaySignature = await hmac(appSecret, new TextEncoder().encode(replayBody));
        const replayUrl = new URL(req.url);
        replayUrl.search = "";
        const replayResponse = await fetch(replayUrl.toString(), {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            "x-hub-signature-256": "sha256=" + replaySignature,
            "x-khan-queue-replay": workerSecret,
          },
          body: replayBody,
        });
        const finished = await admin.rpc("whatsapp_finish_webhook_payload", {
          p_id: row.id,
          p_claim_token: row.claim_token,
          p_success: replayResponse.ok,
          p_error_code: replayResponse.ok ? null : "worker_http_" + replayResponse.status,
        });
        if (finished.error || finished.data !== true) {
          console.error("WhatsApp webhook queue acknowledgement failed:", finished.error?.message || "claim_lost");
          return jsonResponse({ error: "Queue acknowledgement failed." }, 503);
        }
        if (replayResponse.ok) completed++;
        else retrying++;
      } catch (error) {
        const finished = await admin.rpc("whatsapp_finish_webhook_payload", {
          p_id: row.id,
          p_claim_token: row.claim_token,
          p_success: false,
          p_error_code: "worker_fetch_failed",
        });
        if (finished.error) {
          console.error("WhatsApp webhook queue retry update failed:", finished.error.message);
          return jsonResponse({ error: "Queue retry update failed." }, 503);
        }
        retrying++;
      }
    }
    return jsonResponse({ claimed: rows.length, completed, retrying }, 200);
  }

  const rawBody = new Uint8Array(await req.arrayBuffer());
  if (rawBody.byteLength > 1024 * 1024) {
    return jsonResponse({ error: "Payload too large." }, 413);
  }

  const signature = req.headers.get("x-hub-signature-256") || "";
  const supplied = signature.replace(/^sha256=/i, "").toLowerCase();
  const expected = await hmac(appSecret, rawBody);

  if (!/^[0-9a-f]{64}$/.test(supplied) || !timingSafeEqual(supplied, expected)) {
    return jsonResponse({ error: "Invalid signature." }, 401);
  }

  // Merchant-owned WhatsApp numbers use their own Vault token.
  // Central assistant credentials are required only when processing the assistant number.
  if (!/^v[0-9]+\.[0-9]+$/.test(graphVersion)) {
    return jsonResponse({ error: "WhatsApp Graph API version is not configured." }, 503);
  }

  let payload: any;
  try {
    payload = JSON.parse(new TextDecoder().decode(rawBody));
  } catch {
    return jsonResponse({ error: "Invalid JSON." }, 400);
  }

  // Accept only Meta WhatsApp Business Account webhook envelopes.
  // Bound nested arrays before building work to prevent oversized signed batches
  // from creating unbounded database and Graph API activity.
  if (payload?.object !== "whatsapp_business_account" || !Array.isArray(payload?.entry) || payload.entry.length > 20) {
    return jsonResponse({ error: "Invalid WhatsApp webhook envelope." }, 400);
  }

  const inbound: Array<{message:any;value:any;phoneNumberId:string}> = [];
  const statusReceipts: Array<{status:any;phoneNumberId:string}> = [];
  for (const entry of payload.entry) {
    if (!Array.isArray(entry?.changes) || entry.changes.length > 20) {
      return jsonResponse({ error: "Invalid WhatsApp webhook changes." }, 400);
    }
    for (const change of entry.changes) {
      const value = change?.value;
      const phoneId = String(value?.metadata?.phone_number_id || "");
      const messages = Array.isArray(value?.messages) ? value.messages : [];
      const statuses = Array.isArray(value?.statuses) ? value.statuses : [];
      if (messages.length > 100 || inbound.length + messages.length > 100 ||
          statuses.length > 100 || statusReceipts.length + statuses.length > 100) {
        return jsonResponse({ error: "Too many WhatsApp webhook events in one batch." }, 413);
      }
      if (messages.length || statuses.length) {
        if (!/^[0-9]{5,40}$/.test(phoneId)) {
          return jsonResponse({ error: "Invalid WhatsApp receiver identifier." }, 400);
        }
      }
      for (const message of messages) inbound.push({message,value,phoneNumberId:phoneId});
      for (const status of statuses) statusReceipts.push({status,phoneNumberId:phoneId});
    }
  }

  // Normal Meta deliveries are durably accepted before returning 200.
  // Only the authenticated internal worker may replay a payload into the processor.
  const replayToken = req.headers.get("x-khan-queue-replay");
  const workerSecretResult = await admin.rpc("whatsapp_webhook_worker_secret");
  const workerSecret = typeof workerSecretResult.data === "string" ? workerSecretResult.data : "";
  if (workerSecretResult.error || !workerSecret) {
    console.error("WhatsApp webhook worker secret lookup failed.");
    return jsonResponse({ error: "Webhook queue is not configured." }, 503);
  }
  if (replayToken) {
    if (!timingSafeEqual(replayToken, workerSecret)) {
      return jsonResponse({ error: "Forbidden." }, 403);
    }
  } else {
    const queued = await admin.rpc("whatsapp_enqueue_webhook_payload", {
      p_payload: payload,
      p_payload_hash: await sha256(rawBody),
    });
    if (queued.error) {
      console.error("WhatsApp webhook enqueue failed:", queued.error.message);
      return jsonResponse({ error: "Could not queue WhatsApp webhook." }, 503);
    }
    return jsonResponse({ received: true, queued: queued.data === true }, 200);
  }

  // Internal replay continues through the existing idempotent processor.
  // Meta delivery callbacks are authenticated by the same raw-body HMAC above.
  // Match both provider message ID and receiving business phone ID to prevent cross-tenant updates.
  for (const item of statusReceipts) {
    const receipt = item.status;
    const status = String(receipt?.status || "").toLowerCase();
    if (!["sent","delivered","read","failed"].includes(status)) continue;
    const messageId = String(receipt?.id || "");
    const epochSeconds = Number(receipt?.timestamp);
    if (!messageId || messageId.length > 200 || !Number.isFinite(epochSeconds) ||
        epochSeconds <= 0 || epochSeconds > 4102444800) continue;
    const providerTimestamp = new Date(epochSeconds * 1000).toISOString();
    const firstError = Array.isArray(receipt?.errors) ? receipt.errors[0] : null;
    const statusArgs = {
      p_meta_message_id: messageId,
      p_receiver_phone_number_id: item.phoneNumberId,
      p_status: status,
      p_provider_timestamp: providerTimestamp,
      p_error_code: firstError?.code == null ? null : String(firstError.code),
      p_error_title: firstError?.title == null ? null : String(firstError.title),
    };
    const customerStatus = await admin.schema("private").rpc("whatsapp_record_customer_notification_status", statusArgs);
    if (customerStatus.error) {
      console.error("Customer notification status receipt failed:", customerStatus.error.message);
      return jsonResponse({ error: "Could not record WhatsApp delivery status." }, 503);
    }
    const recordedStatus = await admin.schema("private").rpc("whatsapp_record_merchant_order_alert_status", statusArgs);
    if (recordedStatus.error) {
      console.error("Merchant alert status receipt failed:", recordedStatus.error.message);
      return jsonResponse({ error: "Could not record WhatsApp delivery status." }, 503);
    }
  }

  for (const item of inbound) {
    const message=item.message;
    if (!message || typeof message.id !== "string" || message.id.length < 1 ||
        message.id.length > 200 || typeof message.from !== "string" ||
        !/^[0-9]{8,15}$/.test(message.from)) {
      // Ignore malformed individual messages instead of retrying the whole batch.
      continue;
    }
    const sender=String(message.from);
    const senderHash=await hmac(senderHashSecret,sender);
    const phoneNumberId=item.phoneNumberId;
    const isAssistantNumber=Boolean(assistantPhoneNumberId && phoneNumberId===assistantPhoneNumberId);
    const messageType=["text","interactive","button","image","document","audio","video","order","location"].includes(message.type)
      ? message.type
      : "unknown";

    const claimToken=crypto.randomUUID();
    const recorded=await admin.rpc("whatsapp_record_webhook_event",{
      p_provider_message_id:String(message.id),
      p_receiver_phone_number_id:phoneNumberId,
      p_sender_hash:senderHash,
      p_message_type:messageType,
      p_payload_hash:await sha256(JSON.stringify(message)),
      p_claim_token:claimToken,
    });
    if(recorded.error){
      console.error("WhatsApp event record failed:",recorded.error.message);
      return jsonResponse({error:"Could not record WhatsApp event."},503);
    }
    if(recorded.data!==true)continue;

    try{
      if(isAssistantNumber){
        const limit=await admin.rpc("whatsapp_consume_sender_limit",{p_sender_hash:senderHash});
        if(limit.error)throw new Error("whatsapp_rate_limit_failed");
        const incomingText=message.type==="text"?String(message.text?.body||""):
          message.type==="interactive"?String(message.interactive?.button_reply?.id||
            message.interactive?.button_reply?.title||message.interactive?.list_reply?.id||
            message.interactive?.list_reply?.title||""):
          message.type==="button"?String(message.button?.payload||message.button?.text||""):"";
        const selectedId=message.type==="interactive"
          ?String(message.interactive?.list_reply?.id||message.interactive?.button_reply?.id||"")
          :"";
        const managerLanguageResult = await admin.schema("private").rpc("whatsapp_get_manager_language", {
          p_phone_number_id: phoneNumberId, p_sender_hash: senderHash,
        });
        if (managerLanguageResult.error) throw new Error("manager_language_lookup_failed");
        let managerLanguage: "sw" | "en" = managerLanguageResult.data === "en" ? "en" : "sw";
        if (/^(LUGHA|LANGUAGE)$/i.test(incomingText)) {
          await sendText(sender, managerLanguage === "en"
            ? "Choose your manager language by replying: KM_LANG_SW for Kiswahili or KM_LANG_EN for English."
            : "Chagua lugha ya usimamizi kwa kujibu: KM_LANG_SW kwa Kiswahili au KM_LANG_EN kwa English.");
        } else if (/^(KM_LANG_EN|KM_LANG_SW)$/i.test(selectedId || incomingText)) {
          managerLanguage = (selectedId || incomingText) === "KM_LANG_EN" ? "en" : "sw";
          const saved = await admin.schema("private").rpc("whatsapp_set_manager_language", {
            p_phone_number_id: phoneNumberId, p_sender_hash: senderHash, p_language: managerLanguage,
          });
          if (saved.error || saved.data !== true) throw new Error("manager_language_save_failed");
          await sendText(sender, managerLanguage === "en"
            ? "Your manager language is now English. Send MENU any time to open shop services."
            : "Lugha ya usimamizi sasa ni Kiswahili. Tuma MENYU wakati wowote kuona huduma za duka.");
          const linkedManager = await admin.rpc("whatsapp_manager_context", { p_sender_hash: senderHash });
          if (linkedManager.error) throw new Error("whatsapp_operator_lookup_failed");
          const linkedRows = Array.isArray(linkedManager.data) ? linkedManager.data : (linkedManager.data ? [linkedManager.data] : []);
          const linkedRole = String(linkedRows[0]?.operator_role || "").toLowerCase();
          const menuRole: "owner" | "manager" | "staff" = linkedRole === "owner" || linkedRole === "manager" ? linkedRole : "staff";
          await sendManagerMenu(sender, managerLanguage, menuRole);
        } else {
        const managerPrompts: Record<string,string> = {
          KM_DELIVERY: managerLanguage === "en" ? "Delivery management\nReport: DELIVERY REPORT\nCourier registration through the shop WhatsApp: COURIER JOIN | Name | Area | Vehicle type\nExample: COURIER JOIN | Juma | Kinondoni | motorcycle\nThen send: DELIVERY REF | preparing\nAssign: DELIVERY REF | assigned | Juma | 255712345678\nThe courier manages ACCEPT, PICKED UP, ON THE WAY and DELIVERED. Owner-level changes require confirmation." : "Usimamizi wa delivery\nRipoti: DELIVERY RIPOTI\nCourier ajisajili kupitia WhatsApp ya duka: COURIER JIUNGE | Jina | Eneo | Aina ya chombo\nMfano: COURIER JIUNGE | Juma | Kinondoni | motorcycle\nKisha tuma: DELIVERY REJEA | preparing\nKumkabidhi: DELIVERY REJEA | assigned | Juma | 255712345678\nCourier atasimamia KUBALI, NIMECHUKUA, NIKO NJIANI na NIMEFIKISHA. Mabadiliko ya mmiliki yanahitaji uthibitisho.",

          KM_PRODUCTS: managerLanguage === "en" ? "PRODUCTS & VARIANTS\nList products: BIDHAA\nList variants: VARIANT ORODHA Product name\nAdd variant: VARIANT ONGEZA Product | Variant | size=Large,color=Blue | SKU | Price\nEdit variant: VARIANT BADILI Product | Old variant | New variant | size=Large,color=Blue | SKU | Price\nDisable: VARIANT ZIMA Product | Variant\nEnable: VARIANT WASHA Product | Variant\nExample: VARIANT ONGEZA T-Shirt | Blue / Large | size=Large,color=Blue | TS-BL | 25000\nOnly the shop owner or manager can add, edit or activate variants." : "BIDHAA NA VARIANTS\nOrodha ya bidhaa: BIDHAA\nOrodha ya variants: VARIANT ORODHA Jina la bidhaa\nOngeza variant: VARIANT ONGEZA Bidhaa | Variant | size=Large,color=Blue | SKU | Bei\nBadili variant: VARIANT BADILI Bidhaa | Jina la zamani | Jina jipya | size=Large,color=Blue | SKU | Bei\nZima: VARIANT ZIMA Bidhaa | Variant\nWasha: VARIANT WASHA Bidhaa | Variant\nMfano: VARIANT ONGEZA T-Shirt | Blue / Large | size=Large,color=Blue | TS-BL | 25000\nMmiliki au meneja pekee ndiye anayeweza kuongeza, kubadili au kuwasha variants.",
          KM_ADD_PRODUCT: managerLanguage === "en" ? "Add a product using this format (commands are entered in Swahili):\nONGEZA Product name | Price\nExample: ONGEZA Sugar 1kg | 3000" : "Tuma bidhaa mpya kwa muundo huu:\nONGEZA Jina la bidhaa | Bei\nMfano: ONGEZA Sukari 1kg | 3000",
          KM_STAFF: managerLanguage === "en" ? "TEAM MANAGEMENT\nInvite: ADD STAFF Name | Phone | manager/staff\nExample: ADD STAFF Asha | 255712345678 | staff\nList: STAFF\nRemove: REMOVE STAFF Phone\nInvitations are tied to one number, expire after 15 minutes and can be used once. Only the owner can invite or remove staff.\nChange a price: PRICE Product name | New price." : "USIMAMIZI WA TIMU\nAlika: ONGEZA MFANYAKAZI Jina | Simu | manager/staff\nMfano: ONGEZA MFANYAKAZI Asha | 255712345678 | staff\nOrodha: WAFANYAKAZI\nOndoa: ONDOA MFANYAKAZI Simu\nMwaliko ni wa namba maalum, unaisha dakika 15 na hutumika mara moja. Mmiliki pekee ndiye anayeweza kualika au kuondoa timu.\nKubadili bei bado: BEI Jina | Bei mpya.",
          KM_TRANSFERS: managerLanguage === "en"
            ? "VARIANT STOCK TRANSFERS\nVariant management: VARIANT ONGEZA product | variant | size=Large,color=Blue | SKU | price; VARIANT BADILI product | old variant | new variant | attributes | SKU | price; VARIANT ZIMA product | variant; VARIANT WASHA product | variant; VARIANT ORODHA product\nCreate: UGAVI ANZA VARIANT | Source | Destination | Product | Variant | Quantity | Note\nDispatch: UGAVI TUMA VARIANT TR-REFERENCE\nReceive: UGAVI POKEA VARIANT TR-REFERENCE | good | damaged | lost | note\nExample: UGAVI ANZA VARIANT | Main Warehouse | Branch A | T-Shirt | Blue / Large | 12"
            : "UHAMISHO WA STOCK ZA VARIANT\nUsimamizi wa variant: VARIANT ONGEZA bidhaa | variant | size=Large,color=Blue | SKU | bei; VARIANT BADILI bidhaa | jina la zamani | jipya | sifa | SKU | bei; VARIANT ZIMA bidhaa | variant; VARIANT WASHA bidhaa | variant; VARIANT ORODHA bidhaa\nAnzisha: UGAVI ANZA VARIANT | Chanzo | Unakopeleka | Bidhaa | Variant | Kiasi | Maelezo\nToa: UGAVI TUMA VARIANT TR-REJEA\nPokea: UGAVI POKEA VARIANT TR-REJEA | nzuri | zilizoharibika | zilizopotea | maelezo\nMfano: UGAVI ANZA VARIANT | Ghala Kuu | Tawi A | T-shirt | Blue / Large | 12",
          KM_CHANGE_PRICE: managerLanguage === "en" ? "Change a product price using this format (command is entered in Swahili):\nBEI Product name | New price\nExample: BEI Sugar 1kg | 3500" : "Tuma mabadiliko ya bei kwa muundo huu:\nBEI Jina la bidhaa | Bei mpya\nMfano: BEI Sukari 1kg | 3500",
          KM_CONFIRM_ORDER: managerLanguage === "en" ? "Send (Swahili command): THIBITISHA ODA REFERENCE\nExample: THIBITISHA ODA KD-12345" : "Tuma: THIBITISHA ODA REJEA\nMfano: THIBITISHA ODA KD-12345",
          KM_COMPLETE_ORDER: managerLanguage === "en" ? "Send (Swahili command): KAMILISHA ODA REFERENCE\nExample: KAMILISHA ODA KD-12345" : "Tuma: KAMILISHA ODA REJEA\nMfano: KAMILISHA ODA KD-12345",
          KM_CANCEL_ORDER: managerLanguage === "en" ? "Send (Swahili command): GHAIRI ODA REFERENCE\nExample: GHAIRI ODA KD-12345" : "Tuma: GHAIRI ODA REJEA\nMfano: GHAIRI ODA KD-12345",

        };
        const managerCommands: Record<string,string> = {
          KM_SUMMARY:"MUHTASARI",
          KM_ORDERS:"ODA",
          KM_STOCK:"STOCK",
          KM_CREDIT:"DENI",
          KM_PURCHASES:"MANUNUZI",
          KM_MORE:"MENYU"
        };
        if(limit.data!==true){
          await sendText(sender,"Umetuma ujumbe mwingi kwa muda mfupi. Tafadhali subiri dakika chache kisha ujaribu tena.");
        }else if(message.type==="image"){
          await sendText(sender,await handleAssistantProductImage(senderHash,message));
        }else if(managerPrompts[selectedId]){
          await sendText(sender,managerPrompts[selectedId]);
        }else if(/^(MENYU|MENU|MSAADA|HELP)$/i.test(incomingText)){
          const managerContext=await admin.rpc("whatsapp_manager_context",{p_sender_hash:senderHash});
          if(managerContext.error)throw new Error("whatsapp_operator_lookup_failed");
          const managerRows=Array.isArray(managerContext.data)?managerContext.data:
            (managerContext.data?[managerContext.data]:[]);
          if(managerRows[0]?.shop_id){
            const linkedRole = String(managerRows[0]?.operator_role || "").toLowerCase();
            const menuRole: "owner" | "manager" | "staff" = linkedRole === "owner" || linkedRole === "manager" ? linkedRole : "staff";
            await sendManagerMenu(sender, managerLanguage, menuRole);
          }else{
            await sendText(sender,await handleCommand(senderHash,incomingText,String(message.id || ""),sender));
          }
        }else if(selectedId === "KM_MORE"){
          const managerContext = await admin.rpc("whatsapp_manager_context", { p_sender_hash: senderHash });
          if (managerContext.error) throw new Error("whatsapp_operator_lookup_failed");
          const managerRows = Array.isArray(managerContext.data) ? managerContext.data : (managerContext.data ? [managerContext.data] : []);
          if (String(managerRows[0]?.operator_role || "").toLowerCase() === "staff") {
            await sendText(sender, managerLanguage === "en"
              ? "Additional business services are available to the shop owner or manager. Contact them if you need access."
              : "Huduma nyingine zinapatikana kwa mmiliki au meneja wa duka. Wasiliana nao ikiwa unahitaji ruhusa.");
          } else {
            await sendText(sender, await handleCommand(senderHash, "MENYU", String(message.id || ""), sender));
          }
        }else{
          const rawCommand=managerCommands[selectedId]||incomingText;
          const englishAliases: Record<string,string> = {
            SUMMARY:"MUHTASARI", OVERVIEW:"MUHTASARI", REPORT:"RIPOTI", PRODUCTS:"BIDHAA",
            ORDERS:"ODA", PURCHASES:"MANUNUZI", "PURCHASE ORDERS":"MANUNUZI",
            STAFF:"WAFANYAKAZI", TEAM:"WAFANYAKAZI", "DELIVERY REPORT":"DELIVERY RIPOTI",
            COSTS:"GHARAMA", PROFIT:"GHARAMA", "STOCK VALUE":"GHARAMA",
            MENU:"MENYU", HELP:"MENYU"
          };
          let command=englishAliases[rawCommand.trim().toUpperCase()]||rawCommand;
          const commandPrefixes: Array<[RegExp,string]> = [
            [/^ADD\s+PRODUCT\s+/i,"ONGEZA "],
            [/^(?:CHANGE\s+PRICE|PRICE)\s+/i,"BEI "],
            [/^CONFIRM\s+ORDER\s+/i,"THIBITISHA ODA "],
            [/^COMPLETE\s+ORDER\s+/i,"KAMILISHA ODA "],
            [/^CANCEL\s+ORDER\s+/i,"GHAIRI ODA "],
            [/^SET\s+STOCK\s+/i,"WEKA STOCK "],
            [/^ADD\s+STOCK\s+/i,"ONGEZA STOCK "],
            [/^REDUCE\s+STOCK\s+/i,"PUNGUZA STOCK "],
            [/^LIST\s+STAFF$/i,"WAFANYAKAZI"]
          ];
          for (const [pattern,replacement] of commandPrefixes) {
            if (pattern.test(command)) { command=command.replace(pattern,replacement); break; }
          }
          const answer=command
            ?await handleCommand(senderHash,command,String(message.id || ""),sender)
            :(managerLanguage === "en" ? "For now, choose a service from the menu or send MENU to see the available options." : "Kwa sasa chagua huduma kwenye menyu au tuma MENYU kuona chaguo.");
          await sendText(sender,localizeManagerResponse(answer,managerLanguage));
        }
        }
      }else{
        const shopConnection=await admin.rpc("whatsapp_get_meta_webhook_connection",{
          p_phone_number_id:phoneNumberId,
        });
        if(shopConnection.error)throw new Error("merchant_connection_lookup_failed");
        if(!shopConnection.data?.shop_id){
          await admin.rpc("whatsapp_finish_webhook_event",{
            p_provider_message_id:String(message.id),p_claim_token:claimToken,p_status:"ignored",p_error_code:"unmapped_business_number",
          });
          continue;
        }
        const limit=await admin.rpc("whatsapp_consume_sender_limit",{p_sender_hash:senderHash});
        if(limit.error)throw new Error("merchant_rate_limit_failed");
        if(limit.data!==true){
          await sendShopText(phoneNumberId,shopConnection.data.token,sender,
            "Umetuma ujumbe mwingi kwa muda mfupi. Tafadhali subiri dakika chache kisha ujaribu tena.");
        }else{
          await processShopCustomerMessage(message,item.value,phoneNumberId,senderHash);
        }
      }

      const finished=await admin.rpc("whatsapp_finish_webhook_event",{
        p_provider_message_id:String(message.id),p_claim_token:claimToken,p_status:"processed",p_error_code:null,
      });
      if(finished.error || finished.data !== true) {
        console.error("WhatsApp event completion failed:", finished.error?.message || "claim_lost");
        return jsonResponse({ error: "Message completion could not be confirmed." }, 503);
      }
    }catch(error){
      console.error("WhatsApp message processing failed:",String(error));
      await admin.rpc("whatsapp_finish_webhook_event",{
        p_provider_message_id:String(message.id),p_claim_token:claimToken,p_status:"failed",p_error_code:"message_processing_failed",
      });
      return jsonResponse({error:"Message processing failed."},503);
    }
  }

  return jsonResponse({received:true,assistantNumberConfigured:Boolean(assistantPhoneNumberId)});
});
