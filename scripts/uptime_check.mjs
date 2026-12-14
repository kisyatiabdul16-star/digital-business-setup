import assert from "node:assert/strict";

const base = "https://kisyatiabdul16-star.github.io/digital-business-setup";
const version = new Date().toISOString();
const pages = [
  ["/", "text/html"],
  ["/login.html", "text/html"],
  ["/about.html", "text/html"],
  ["/privacy.html", "text/html"],
  ["/terms.html", "text/html"],
  ["/robots.txt", "text/plain"],
  ["/sitemap.xml", "xml"],
  ["/store.html?shop=khan-test-store-36a2d1a6", "text/html"],
  ["/dashboard.html", "text/html"],
  ["/orders.html", "text/html"],
  ["/whatsapp-manager.html", "text/html"]
];

for (const [path, expectedType] of pages) {
  const response = await fetch(`${base}${path}${path.includes("?") ? "&" : "?"}uptime=${encodeURIComponent(version)}`, {
    redirect: "follow",
    headers: { "cache-control": "no-cache" }
  });
  assert.equal(response.status, 200, `HTTP ${response.status} for ${path}`);
  const contentType = response.headers.get("content-type") || "";
  assert(contentType.includes(expectedType), `Unexpected content type for ${path}: ${contentType}`);
  const body = await response.text();
  assert(body.length > 50, `Empty or truncated response for ${path}`);
  if (path === "/dashboard.html" || path === "/orders.html" || path === "/whatsapp-manager.html") {
    assert(/name=["']robots["'][^>]*noindex/i.test(body), `${path} must remain noindex`);
  }
  if (path === "/privacy.html") assert(body.includes("Sera ya Faragha"), "Privacy policy title is missing.");
  if (path === "/terms.html") assert(body.includes("Masharti ya Matumizi"), "Terms page title is missing.");
  console.log(`PASS ${response.status} ${path} (${body.length} bytes)`);
}

const edge = await fetch("https://mrtfagryspzupulbutra.supabase.co/functions/v1/public-order", {
  method: "OPTIONS",
  headers: {
    Origin: "https://kisyatiabdul16-star.github.io",
    "Access-Control-Request-Method": "POST",
    "Access-Control-Request-Headers": "apikey,authorization,content-type"
  }
});
assert.equal(edge.status, 200, `Public-order CORS preflight returned ${edge.status}`);
assert.equal(edge.headers.get("access-control-allow-origin"), "https://kisyatiabdul16-star.github.io",
  "Public-order CORS origin does not match the production storefront.");
console.log("PASS public-order Edge Function CORS preflight");

// WhatsApp Edge Functions must answer browser preflight requests for the exact
// production origin while refusing unauthenticated commands.
for (const slug of ["whatsapp-platform", "whatsapp-catalog-sync"]) {
  const preflight = await fetch(`https://mrtfagryspzupulbutra.supabase.co/functions/v1/${slug}`, {
    method: "OPTIONS",
    headers: {
      Origin: "https://kisyatiabdul16-star.github.io",
      "Access-Control-Request-Method": "POST",
      "Access-Control-Request-Headers": "apikey,authorization,content-type"
    }
  });
  assert.equal(preflight.status, 200, `${slug} CORS preflight returned ${preflight.status}`);
  assert.equal(
    preflight.headers.get("access-control-allow-origin"),
    "https://kisyatiabdul16-star.github.io",
    `${slug} CORS origin does not match the production site.`
  );

  const unauthenticated = await fetch(`https://mrtfagryspzupulbutra.supabase.co/functions/v1/${slug}`, {
    method: "POST",
    headers: {
      Origin: "https://kisyatiabdul16-star.github.io",
      "Content-Type": "application/json"
    },
    body: JSON.stringify({ action: "status" })
  });
  assert.equal(
    unauthenticated.status,
    401,
    `${slug} must reject unauthenticated requests (received ${unauthenticated.status}).`
  );
  console.log(`PASS ${slug} CORS preflight and unauthenticated-request rejection`);
}

// A webhook challenge with an incorrect token must never be accepted.
const badWebhookChallenge = await fetch(
  "https://mrtfagryspzupulbutra.supabase.co/functions/v1/whatsapp-webhook?hub.mode=subscribe&hub.verify_token=invalid-smoke-token&hub.challenge=smoke"
);
assert.equal(badWebhookChallenge.status, 403, "WhatsApp webhook accepted an invalid verification token.");
console.log("PASS WhatsApp webhook rejects an invalid verification token");

