import { createClient } from "npm:@supabase/supabase-js@2.120.0";

const ORIGIN = "https://kisyatiabdul16-star.github.io";
const headers = {
  "Access-Control-Allow-Origin": ORIGIN,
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
    headers: { ...headers, "Content-Type": "application/json; charset=utf-8" },
  });
}

function getServiceKey(): string {
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (legacy) return legacy;
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}");
    return String(keys.default || "");
  } catch {
    return "";
  }
}

const url = Deno.env.get("SUPABASE_URL") || "";
const serviceKey = getServiceKey();
if (!url || !serviceKey) throw new Error("Platform admin server credentials are missing.");

const server = createClient(url, serviceKey, {
  auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
});

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    if (req.headers.get("origin") !== ORIGIN) return new Response("Forbidden", { status: 403 });
    return new Response("ok", { headers });
  }
  if (req.method !== "POST") return reply({ error: "Method not allowed." }, 405);
  if (req.headers.get("origin") !== ORIGIN) return reply({ error: "Origin is not allowed." }, 403);

  const bearer = (req.headers.get("authorization") || "").match(/^Bearer\s+(.+)$/i)?.[1];
  if (!bearer || bearer.length < 20 || bearer.length > 10000) {
    return reply({ error: "Authentication required." }, 401);
  }

  let body: Record<string, unknown>;
  try {
    const raw = await req.text();
    if (new TextEncoder().encode(raw).byteLength > 2048) return reply({ error: "Request too large." }, 413);
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("invalid");
    body = parsed;
  } catch {
    return reply({ error: "Invalid request." }, 400);
  }

  if (body.action !== "status" && body.action !== "overview" && body.action !== "audit") return reply({ error: "Unsupported action." }, 400);
  const { data: authData, error: authError } = await server.auth.getUser(bearer);
  if (authError || !authData.user) return reply({ error: "Session expired. Sign in again." }, 401);

  const userId = authData.user.id;
  const requestId = crypto.randomUUID();
  const { data: adminRecord, error: adminError } = await server.schema("private")
    .from("platform_admins")
    .select("role,status,display_label,approved_at")
    .eq("user_id", userId)
    .maybeSingle();

  if (adminError) {
    console.error("Platform admin lookup failed:", adminError.message);
    return reply({ error: "Admin authorization service unavailable." }, 503);
  }

  if (!adminRecord || adminRecord.status !== "active" || !adminRecord.approved_at) {
    const audit = await server.schema("private").from("platform_admin_audit").insert({
      actor_user_id: userId,
      actor_role: adminRecord?.role || null,
      action: "platform_admin.status",
      outcome: "denied",
      request_id: requestId,
      source: "dashboard",
      metadata: { reason: "not_active_admin" },
    });
    if (audit.error) {
      console.error("Denied admin audit insert failed:", audit.error.message);
      return reply({ error: "Security audit unavailable; request denied." }, 503);
    }
    return reply({ error: "Akaunti hii haijaidhinishwa kuwa Platform Admin." }, 403);
  }

  if (body.action === "audit") {
    const { data: events, error: auditReadError } = await server.schema("private")
      .from("platform_admin_audit")
      .select("action,actor_role,outcome,source,target_type,created_at")
      .order("created_at", { ascending: false })
      .limit(25);
    if (auditReadError) {
      console.error("Platform audit read failed:", auditReadError.message);
      return reply({ error: "Audit history is temporarily unavailable." }, 503);
    }
    return reply({
      authorized: true,
      events: (events || []).map(event => ({
        action: event.action,
        actorRole: event.actor_role,
        outcome: event.outcome,
        source: event.source,
        targetType: event.target_type,
        createdAt: event.created_at,
      })),
    });
  }

  if (body.action === "overview") {
    const since = new Date(Date.now() - 30 * 24 * 60 * 60 * 1000).toISOString();
    const [shops, activeShops, products, orders, recentOrders, paidOrders, paymentIntents] = await Promise.all([
      server.from("shops").select("id", { count: "exact", head: true }),
      server.from("shops").select("id", { count: "exact", head: true }).eq("status", "active"),
      server.from("products").select("id", { count: "exact", head: true }),
      server.from("orders").select("id", { count: "exact", head: true }),
      server.from("orders").select("id", { count: "exact", head: true }).gte("created_at", since),
      server.from("orders").select("id", { count: "exact", head: true }).eq("payment_status", "paid"),
      server.schema("private").from("order_payment_intents").select("id", { count: "exact", head: true }),
    ]);
    const queryErrors = [shops, activeShops, products, orders, recentOrders, paidOrders, paymentIntents].filter(x => x.error);
    if (queryErrors.length) {
      console.error("Platform overview query failed:", queryErrors.map(x => x.error?.message));
      return reply({ error: "Platform overview is temporarily unavailable." }, 503);
    }
    const metrics = { shopsTotal: shops.count ?? 0, shopsActive: activeShops.count ?? 0, productsTotal: products.count ?? 0, ordersTotal: orders.count ?? 0, ordersLast30Days: recentOrders.count ?? 0, ordersMarkedPaid: paidOrders.count ?? 0, paymentIntentsTotal: paymentIntents.count ?? 0, generatedAt: new Date().toISOString(), windowDays: 30 };
    const overviewAudit = await server.schema("private").from("platform_admin_audit").insert({ actor_user_id: userId, actor_role: adminRecord.role, action: "platform_admin.overview", outcome: "success", request_id: requestId, source: "dashboard", metadata: { metrics: "aggregate_counts", window_days: 30 } });
    if (overviewAudit.error) {
      console.error("Platform overview audit failed:", overviewAudit.error.message);
      return reply({ error: "Security audit could not be recorded; request denied." }, 503);
    }
    return reply({ authorized: true, admin: { role: adminRecord.role, label: adminRecord.display_label || null, approvedAt: adminRecord.approved_at }, capabilities: ["platform.read_overview", "platform.read_audit"], writeActionsEnabled: false, metrics });
  }

  const audit = await server.schema("private").from("platform_admin_audit").insert({
    actor_user_id: userId,
    actor_role: adminRecord.role,
    action: "platform_admin.status",
    outcome: "success",
    request_id: requestId,
    source: "dashboard",
    metadata: { status: adminRecord.status },
  });
  if (audit.error) {
    console.error("Platform admin audit insert failed:", audit.error.message);
    return reply({ error: "Security audit could not be recorded; request denied." }, 503);
  }

  return reply({
    authorized: true,
    admin: {
      role: adminRecord.role,
      label: adminRecord.display_label || null,
      approvedAt: adminRecord.approved_at,
    },
    capabilities: ["platform.read_overview", "platform.read_audit"],
    writeActionsEnabled: false,
  });
});
