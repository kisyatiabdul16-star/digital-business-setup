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

if (secretKeysRaw) {
  try {
    const keys = JSON.parse(secretKeysRaw);
    serviceKey = keys.default || serviceKey;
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
const appSecret = Deno.env.get("WHATSAPP_APP_SECRET") || "";
const accessToken = Deno.env.get("WHATSAPP_ACCESS_TOKEN") || "";
const assistantPhoneNumberId = Deno.env.get("WHATSAPP_PHONE_NUMBER_ID") || "";
const senderHashSecret = Deno.env.get("WHATSAPP_SENDER_HASH_SECRET") || "";
const graphVersion = Deno.env.get("WHATSAPP_GRAPH_API_VERSION") || "";
const assistantDisplayNumber = Deno.env.get("WHATSAPP_ASSISTANT_DISPLAY_NUMBER") || "";

async function sendText(recipient: string, body: string): Promise<void> {
  if (!accessToken || !assistantPhoneNumberId || !/^v[0-9]+\.[0-9]+$/.test(graphVersion)) {
    throw new Error("whatsapp_sender_not_configured");
  }

  const response = await fetch(
    "https://graph.facebook.com/" + graphVersion + "/" + assistantPhoneNumberId + "/messages",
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
        text: { preview_url: false, body: body.slice(0, 3800) },
      }),
    },
  );

  if (!response.ok) {
    const detail = await response.text().catch(() => "");
    console.error("WhatsApp send failed:", response.status, detail.slice(0, 400));
    throw new Error("whatsapp_send_failed");
  }
}

function money(value: unknown, currency = "TZS"): string {
  return Number(value || 0).toLocaleString("en-US", {
    minimumFractionDigits: 0,
    maximumFractionDigits: 2,
  }) + " " + currency;
}

function statusText(value: string): string {
  const labels: Record<string, string> = {
    pending: "Inasubiri",
    confirmed: "Imethibitishwa",
    completed: "Imekamilika",
    cancelled: "Imeghairiwa",
  };
  return labels[value] || value;
}

async function handleCommand(senderHash: string, input: string): Promise<string> {
  const message = cleanText(input);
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
    return "Hongera! Namba yako imeunganishwa na duka la " + result.data.shop_name + ".\n\nTuma MENYU kuona huduma.";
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

  if (/^(MENYU|MENU|MSAADA|HELP)$/i.test(message)) {
    return [
      "KHAN DIGITAL · " + String(operator.shop_name).toUpperCase(),
      "Amri zinazopatikana:",
      "MUHTASARI — muhtasari wa biashara",
      "BIDHAA — bidhaa 10 za karibuni",
      "ODA — oda 5 za karibuni",
      "ONGEZA jina la bidhaa | bei — ongeza bidhaa",
      "THIBITISHA msimbo — thibitisha bidhaa mpya",
      "GHAIRI msimbo — kataa mabadiliko",
      "",
      "Mfano: ONGEZA Sukari 1kg | 3000",
    ].join("\n");
  }

  if (/^(MUHTASARI|SUMMARY)$/i.test(message)) {
    const result = await admin.rpc("whatsapp_manager_summary", {
      p_sender_hash: senderHash,
    });
    if (result.error) throw new Error("whatsapp_summary_failed");
    const summary = result.data || {};
    return [
      "MUHTASARI WA " + String(summary.shop_name || operator.shop_name).toUpperCase(),
      "Bidhaa zote: " + summary.products_total,
      "Bidhaa zinazopatikana: " + summary.products_available,
      "Oda zote: " + summary.orders_total,
      "Oda zinazosubiri: " + summary.orders_pending,
      "Oda za leo: " + summary.orders_today,
    ].join("\n");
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

  if (/^(ODA|ODA ZANGU|ORDERS)$/i.test(message)) {
    const result = await admin.rpc("whatsapp_manager_orders", {
      p_sender_hash: senderHash,
    });
    if (result.error) throw new Error("whatsapp_orders_failed");
    const orders = Array.isArray(result.data) ? result.data : [];
    if (orders.length === 0) return "Bado hakuna oda zilizopokelewa.";
    return "ODA ZA KARIBUNI\n" + orders.map((order: any) =>
      order.reference + " · " + statusText(order.status) + " · " + money(order.total, order.currency)
    ).join("\n");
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

  const confirmMatch = message.match(/^(?:THIBITISHA|CONFIRM)\s+([0-9]{8})$/i);
  if (confirmMatch) {
    const confirmationHash = await sha256(confirmMatch[1]);
    const result = await admin.rpc("whatsapp_manager_confirm_add_product", {
      p_sender_hash: senderHash,
      p_confirmation_hash: confirmationHash,
    });
    if (result.error) throw new Error("whatsapp_product_confirm_failed");
    if (!result.data || result.data.success !== true) {
      if (result.data && result.data.reason === "confirmation_expired") {
        return "Muda wa uthibitisho umeisha. Anzisha tena ombi la kuongeza bidhaa.";
      }
      if (result.data && result.data.reason === "permission_denied") {
        return "Ruhusa yako imeondolewa. Wasiliana na mmiliki wa duka.";
      }
      if (result.data && result.data.reason === "duplicate_product") {
        return "Bidhaa yenye jina hilo tayari imeongezwa. Hakuna mabadiliko yaliyofanyika.";
      }
      return "Msimbo si sahihi, umetumika au umeisha muda wake.";
    }
    return "Bidhaa imeongezwa.\n" + result.data.name + " — " + money(result.data.price, currency) +
      "\nSasa inaonekana kwenye katalogi ya Khan Digital.";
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

  return "Sijaelewa amri hiyo. Tuma MENYU kuona amri zinazopatikana. Mfano wa kuongeza bidhaa: ONGEZA jina la bidhaa | bei";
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

  if (
    !accessToken ||
    !assistantPhoneNumberId ||
    !/^v[0-9]+\.[0-9]+$/.test(graphVersion)
  ) {
    return jsonResponse({ error: "WhatsApp sender is not configured." }, 503);
  }

  let payload: any;
  try {
    payload = JSON.parse(new TextDecoder().decode(rawBody));
  } catch {
    return jsonResponse({ error: "Invalid JSON." }, 400);
  }

  const inbound: any[] = [];
  for (const entry of payload?.entry || []) {
    for (const change of entry?.changes || []) {
      const value = change?.value;
      if (!value || !value.metadata) continue;
      if (String(value.metadata.phone_number_id || "") !== assistantPhoneNumberId) continue;
      for (const message of value.messages || []) {
        inbound.push(message);
      }
    }
  }

  for (const message of inbound) {
    if (!message || !message.id || !message.from) continue;

    const sender = String(message.from);
    const senderHash = await hmac(senderHashSecret, sender);
    const messageType = ["text", "interactive", "button", "image", "document", "audio", "video"].includes(message.type)
      ? message.type
      : "unknown";

    const recorded = await admin.rpc("whatsapp_record_webhook_event", {
      p_provider_message_id: String(message.id),
      p_receiver_phone_number_id: assistantPhoneNumberId,
      p_sender_hash: senderHash,
      p_message_type: messageType,
      p_payload_hash: await sha256(rawBody),
    });

    if (recorded.error) {
      console.error("WhatsApp event insert failed:", recorded.error.message);
      return jsonResponse({ error: "Could not record WhatsApp event." }, 503);
    }
    if (recorded.data !== true) continue;

    try {
      const limit = await admin.rpc("whatsapp_consume_sender_limit", {
        p_sender_hash: senderHash,
      });
      if (limit.error) throw new Error("whatsapp_rate_limit_failed");

      let reply: string;
      if (limit.data !== true) {
        reply = "Umetuma ujumbe mwingi kwa muda mfupi. Tafadhali subiri dakika chache kisha ujaribu tena.";
      } else {
        let incomingText = "";
        if (message.type === "text") incomingText = message.text?.body || "";
        if (message.type === "interactive") {
          incomingText = message.interactive?.button_reply?.id ||
            message.interactive?.button_reply?.title ||
            message.interactive?.list_reply?.id ||
            message.interactive?.list_reply?.title || "";
        }
        if (message.type === "button") incomingText = message.button?.text || "";

        if (!incomingText) {
          reply = "Kwa sasa tuma ujumbe wa maandishi. Tuma MENYU kuona huduma.";
        } else {
          reply = await handleCommand(senderHash, incomingText);
        }
      }

      await sendText(sender, reply);
      const finished = await admin.rpc("whatsapp_finish_webhook_event", {
        p_provider_message_id: String(message.id),
        p_status: "processed",
        p_error_code: null,
      });
      if (finished.error) {
        console.error("WhatsApp event completion failed:", finished.error.message);
      }
    } catch (error) {
      console.error("WhatsApp message processing failed:", String(error));
      await admin.rpc("whatsapp_finish_webhook_event", {
        p_provider_message_id: String(message.id),
        p_status: "failed",
        p_error_code: "message_processing_failed",
      });
      return jsonResponse({ error: "Message processing failed." }, 503);
    }
  }

  return jsonResponse({ received: true, assistantNumberConfigured: Boolean(assistantDisplayNumber) });
});
