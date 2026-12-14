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

async function writeAudit(input: { actor_user_id: string; actor_role: string | null; action: string; outcome: string; request_id: string; source: string; target_type?: string | null; target_id?: string | null; metadata?: Record<string, unknown> }) {
  return await server.rpc("platform_admin_audit_write", {
    p_actor_user_id: input.actor_user_id, p_actor_role: input.actor_role,
    p_action: input.action, p_outcome: input.outcome, p_request_id: input.request_id,
    p_source: input.source, p_target_type: input.target_type ?? null,
    p_target_id: input.target_id ?? null, p_metadata: input.metadata ?? {},
  });
}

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

  if (body.action !== "status" && body.action !== "overview" && body.action !== "audit" && body.action !== "health") return reply({ error: "Unsupported action." }, 400);
  const { data: authData, error: authError } = await server.auth.getUser(bearer);
  if (authError || !authData.user) return reply({ error: "Session expired. Sign in again." }, 401);

  const userId = authData.user.id;
  const requestId = crypto.randomUUID();
  const { data: adminRecord, error: adminError } = await server.rpc("platform_admin_lookup", { p_user_id: userId });

  if (adminError) {
    console.error("Platform admin lookup failed:", adminError.message);
    return reply({ error: "Admin authorization service unavailable." }, 503);
  }

  if (!adminRecord || adminRecord.status !== "active" || !adminRecord.approved_at) {
    const audit = await writeAudit({ actor_user_id: userId, actor_role: adminRecord?.role || null, action: "platform_admin.status", outcome: "denied", request_id: requestId, source: "dashboard", metadata: { reason: "not_active_admin" } });
    if (audit.error) {
      console.error("Denied admin audit insert failed:", audit.error.message);
      return reply({ error: "Security audit unavailable; request denied." }, 503);
    }
    return reply({ error: "Akaunti hii haijaidhinishwa kuwa Platform Admin." }, 403);
  }

  if (body.action === "health") {
    const { data: snapshot, error: healthError } = await server.rpc("whatsapp_operational_health_snapshot");
    if (healthError || !snapshot || typeof snapshot !== "object") {
      console.error("Platform health snapshot failed:", healthError?.message || "empty snapshot");
      return reply({ error: "System health is temporarily unavailable." }, 503);
    }
    const s = snapshot as Record<string, any>;
    const scheduler = s.scheduler || {};
    const health = {
      generatedAt: s.generated_at || new Date().toISOString(),
      shops: { total: Number(s.shops?.shop_count || 0) },
      orders: {
        total: Number(s.orders?.total_orders || 0),
        pending: Number(s.orders?.pending_orders || 0),
        confirmed: Number(s.orders?.confirmed_orders || 0),
        completed: Number(s.orders?.completed_orders || 0),
        cancelled: Number(s.orders?.cancelled_orders || 0),
      },
      webhooks: {
        failed: Number(s.webhooks?.failed_events || 0),
        stale: Number(s.webhooks?.stale_received_events || 0),
        receivedLast24Hours: Number(s.webhooks?.received_last_24h || 0),
      },
      whatsapp: {
        activeConnections: Number(s.whatsapp_connections?.active_connections || 0),
        attentionConnections: Number(s.whatsapp_connections?.attention_connections || 0),
        expiredTokens: Number(s.whatsapp_connections?.expired_active_tokens || 0),
        liveReady: s.health_flags?.whatsapp_live_ready === true,
      },
      notifications: {
        sent: Number(s.notifications?.sent_total || 0),
        failed: Number(s.notifications?.failed_total || 0),
        staleClaims: Number(s.notifications?.stale_claims || 0),
        manualReview: Number(s.notifications?.ambiguous_send_reviews || 0),
      },
      inventory: {
        balanceRows: Number(s.inventory?.balance_rows || 0),
        movementRows: Number(s.inventory?.movement_rows || 0),
      },
      scheduler: {
        ready: scheduler.scheduler_ready === true,
        notificationScheduleActive: scheduler.notification_schedule_active === true,
        pgNetEnabled: scheduler.pg_net_enabled === true,
        projectUrlConfigured: scheduler.project_url_present === true,
        workerSecretConfigured: scheduler.worker_secret_present === true,
      },
      flags: {
        webhookFailures: s.health_flags?.webhook_failures_present === true,
        webhookBacklog: s.health_flags?.webhook_backlog_present === true,
        expiredTokens: s.health_flags?.expired_whatsapp_tokens_present === true,
        notificationRecovery: s.health_flags?.notification_claim_recovery_needed === true,
        notificationManualReview: s.health_flags?.notification_manual_review_required === true,
      },
    };
    const audit = await writeAudit({ actor_user_id: userId, actor_role: adminRecord.role, action: "platform_admin.health", outcome: "success", request_id: requestId, source: "dashboard", metadata: { response: "sanitized_operational_snapshot" } });
    if (audit.error) {
      console.error("Platform health audit failed:", audit.error.message);
      return reply({ error: "Security audit could not be recorded; request denied." }, 503);
    }
    return reply({ authorized: true, health });
  }

  if (body.action === "audit") {
    const { data: events, error: auditReadError } = await server.rpc("platform_admin_audit_recent");
    if (auditReadError) {
      console.error("Platform audit read failed:", auditReadError.message);
      return reply({ error: "Audit history is temporarily unavailable." }, 503);
    }
    return reply({
      authorized: true,
      events: (Array.isArray(events) ? events : []).map((event: Record<string, any>) => ({
        action: event.action, actorRole: event.actor_role, outcome: event.outcome,
        source: event.source, targetType: event.target_type, createdAt: event.created_at,
      })),
    });
  }

  if (body.action === "overview") {
    const { data: snapshot, error: overviewError } = await server.rpc("platform_admin_overview_snapshot");
    if (overviewError || !snapshot || typeof snapshot !== "object") {
      console.error("Platform overview snapshot failed:", overviewError?.message || "empty snapshot");
      return reply({ error: "Platform overview is temporarily unavailable." }, 503);
    }
    const metrics = {
      shopsTotal: Number(snapshot.shops_total || 0),
      shopsActive: Number(snapshot.shops_active || 0),
      productsTotal: Number(snapshot.products_total || 0),
      ordersTotal: Number(snapshot.orders_total || 0),
      ordersLast30Days: Number(snapshot.orders_last_30_days || 0),
      ordersMarkedPaid: Number(snapshot.orders_marked_paid || 0),
      paymentIntentsTotal: Number(snapshot.payment_intents_total || 0),
      paymentIntentsPending: Number(snapshot.payment_intents_pending || 0),
      registeredAccounts: Number(snapshot.registered_accounts || 0),
      accountsActiveLast30Days: Number(snapshot.accounts_active_last_30_days || 0),
      merchantAccounts: Number(snapshot.merchant_accounts || 0),
      customersWithOrders: Number(snapshot.customers_with_orders || 0),
      whatsappCustomerProfiles: Number(snapshot.whatsapp_customer_profiles || 0),
      whatsappCustomersActiveLast30Days: Number(snapshot.whatsapp_customers_active_last_30_days || 0),
      generatedAt: snapshot.generated_at || new Date().toISOString(),
      windowDays: Number(snapshot.window_days || 30),
    };
    const overviewAudit = await writeAudit({ actor_user_id: userId, actor_role: adminRecord.role, action: "platform_admin.overview", outcome: "success", request_id: requestId, source: "dashboard", metadata: { metrics: "aggregate_counts", window_days: 30 } });
    if (overviewAudit.error) {
      console.error("Platform overview audit failed:", overviewAudit.error.message);
      return reply({ error: "Security audit could not be recorded; request denied." }, 503);
    }
    return reply({ authorized: true, admin: { role: adminRecord.role, label: adminRecord.display_label || null, approvedAt: adminRecord.approved_at }, capabilities: ["platform.read_overview", "platform.read_audit"], writeActionsEnabled: false, metrics });
  }

  const audit = await writeAudit({ actor_user_id: userId, actor_role: adminRecord.role, action: "platform_admin.status", outcome: "success", request_id: requestId, source: "dashboard", metadata: { status: adminRecord.status } });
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
