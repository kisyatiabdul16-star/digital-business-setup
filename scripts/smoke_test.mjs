import assert from "node:assert/strict";
import { chromium } from "playwright";
import AxeBuilder from "@axe-core/playwright";

const baseUrl = "https://kisyatiabdul16-star.github.io/digital-business-setup";
const cacheVersion = process.env.DBS_SMOKE_VERSION || Date.now().toString();
const liveUrl = path => `${baseUrl}${path}${path.includes("?") ? "&" : "?"}v=${encodeURIComponent(cacheVersion)}`;
const shopSlug = process.env.DBS_SMOKE_SHOP_SLUG || "khan-test-store-36a2d1a6";
const browser = await chromium.launch({ headless: true });
const context = await browser.newContext();
const pageErrors = [];
const page = await context.newPage();

page.on("pageerror", error => pageErrors.push(error.message));

async function assertAccessible(currentPage, label) {
  const results = await new AxeBuilder({ page: currentPage })
    .withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22aa"])
    .analyze();
  const blockers = results.violations.filter(item => item.impact === "critical" || item.impact === "serious");
  assert.equal(
    blockers.length,
    0,
    label + " has serious/critical accessibility violations: " +
      JSON.stringify(blockers.map(item => ({ id: item.id, impact: item.impact, description: item.description, nodes: item.nodes.map(node => node.target) })))
  );
}

try {
  // Google discovery basics: verify the deployed homepage metadata, robots policy and sitemap.
  const homeResponse = await page.goto(liveUrl("/"), { waitUntil: "domcontentloaded" });
  assert(homeResponse?.ok(), "Homepage HTTP response was not successful.");
  await assertAccessible(page, "Public homepage");
  const seo = await page.evaluate(() => {
    const structured = document.querySelector('script[type="application/ld+json"]');
    return {
      title: document.title,
      description: document.querySelector('meta[name="description"]')?.content || "",
      robots: document.querySelector('meta[name="robots"]')?.content || "",
      canonical: document.querySelector('link[rel="canonical"]')?.href || "",
      structuredData: structured?.textContent || ""
    };
  });
  assert(seo.title.includes("Khan Digital"), "Homepage title does not identify Khan Digital.");
  assert(seo.description.length >= 80, "Homepage meta description is missing or too short.");
  assert(/index,follow/i.test(seo.robots), "Homepage robots directive must allow indexing.");
  assert.equal(seo.canonical, baseUrl + "/", "Homepage canonical URL is incorrect.");
  const structuredData = JSON.parse(seo.structuredData);
  const graph = Array.isArray(structuredData["@graph"]) ? structuredData["@graph"] : [structuredData];
  const appData = graph.find(item => item["@type"] === "SoftwareApplication");
  assert(appData, "SoftwareApplication structured data is missing.");
  assert.equal(appData.name, "Khan Digital", "SoftwareApplication structured data has the wrong name.");
  assert.equal(appData.developer?.name, "Khan Developer", "SoftwareApplication developer identity is missing.");
  assert.equal(appData.creator?.name, "Khan Developer", "SoftwareApplication creator identity is missing.");

  const robotsResponse = await page.request.get(liveUrl("/robots.txt"));
  assert(robotsResponse.ok(), "robots.txt is not publicly reachable.");
  const robotsText = await robotsResponse.text();
  assert(/User-agent:\s*\*/i.test(robotsText), "robots.txt has no wildcard crawler policy.");
  assert(robotsText.includes(baseUrl + "/sitemap.xml"), "robots.txt does not advertise the sitemap.");

  const sitemapResponse = await page.request.get(liveUrl("/sitemap.xml"));
  assert(sitemapResponse.ok(), "sitemap.xml is not publicly reachable.");
  const sitemapText = await sitemapResponse.text();
  assert(sitemapText.includes(baseUrl + "/"), "sitemap.xml does not include the canonical homepage.");
  for (const publicPath of ["/about.html", "/privacy.html", "/terms.html"]) {
    assert(sitemapText.includes(baseUrl + publicPath), "sitemap.xml is missing " + publicPath);
  }
  const legalNavigation = await page.locator(".legal-links a").evaluateAll(links => links.map(link => link.getAttribute("href")));
  assert(legalNavigation.includes("./privacy.html") && legalNavigation.includes("./terms.html"),
    "Homepage must expose privacy and terms links, including on mobile layouts.");

  for (const privatePath of ["/login.html", "/dashboard.html", "/orders.html", "/whatsapp-manager.html", "/platform-admin.html", "/finance.html"]) {
    const privateResponse = await page.request.get(liveUrl(privatePath));
    assert(privateResponse.ok(), privatePath + " is not publicly reachable.");
    assert(/<meta[^>]+name=["']robots["'][^>]+content=["'][^"']*noindex/i.test(await privateResponse.text()),
      privatePath + " must remain noindex.");
  }

  const aboutResponse = await page.request.get(liveUrl("/about.html"));
  assert(aboutResponse.ok(), "Khan Digital about page is not publicly reachable.");
  const aboutHtml = await aboutResponse.text();
  assert(aboutHtml.includes("<title>Kuhusu Khan Digital | Khan Digital Tanzania</title>"),
    "About page title is missing or incorrect.");
  assert(aboutHtml.includes('<link rel="canonical" href="' + baseUrl + '/about.html">'),
    "About page canonical URL is missing or incorrect.");
  assert(aboutHtml.includes('<meta property="og:url" content="' + baseUrl + '/about.html">'),
    "About page Open Graph URL is missing or incorrect.");
  assert(!aboutHtml.includes("kisyatiabd16-star.github.io"),
    "About page contains an incorrect GitHub Pages owner URL.");
  const aboutJsonLdStart = aboutHtml.indexOf('<script type="application/ld+json">');
  const aboutJsonLdEnd = aboutHtml.indexOf("</script>", aboutJsonLdStart);
  assert(aboutJsonLdStart >= 0 && aboutJsonLdEnd > aboutJsonLdStart,
    "About page JSON-LD script block is missing.");
  const aboutJsonLd = JSON.parse(aboutHtml.slice(
    aboutJsonLdStart + '<script type="application/ld+json">'.length,
    aboutJsonLdEnd
  ));
  assert(aboutJsonLd, "About page structured data is invalid JSON.");
  assert(aboutJsonLd["@graph"].some(item => item["@type"] === "WebPage" && item.url === baseUrl + "/about.html"),
    "About page structured data URL is missing or incorrect.");
  assert(/<meta[^>]+name="description"/i.test(aboutHtml), "About page description is missing.");
  assert(aboutHtml.includes('"name": "Khan Developer"'), "About page does not identify Khan Developer.");
  assert(aboutHtml.includes('"@type": "WebPage"'), "About page WebPage structured data is missing.");

  for (const [path, expectedTitle] of [
    ["/privacy.html", "<title>Sera ya Faragha | Khan Digital</title>"],
    ["/terms.html", "<title>Masharti ya Matumizi | Khan Digital</title>"]
  ]) {
    const response = await page.request.get(liveUrl(path));
    assert(response.ok(), path + " is not publicly reachable.");
    const html = await response.text();
    assert(html.includes(expectedTitle), path + " title is missing or incorrect.");
    assert(html.includes('<meta name="robots" content="index,follow">'), path + " must be indexable.");
    assert(html.includes(baseUrl + path), path + " canonical URL is missing.");
    await page.goto(liveUrl(path), { waitUntil: "domcontentloaded" });
    await assertAccessible(page, path);
  }

  // Finance workspace: verify private-page SEO policy, published UI structure and fail-closed auth.
  const financeResponse = await page.request.get(liveUrl("/finance.html"));
  assert(financeResponse.ok(), "Finance workspace page is not publicly reachable.");
  const financeHtml = await financeResponse.text();
  assert(/name="robots" content="noindex,follow"/i.test(financeHtml), "Finance workspace must not be indexed.");
  for (const section of ["Matumizi", "Wafanyakazi", "Mishahara", "Kodi"]) {
    assert(financeHtml.includes(section), "Finance workspace is missing the " + section + " module.");
  }
  assert(financeHtml.includes('finance_workspace_snapshot'), "Finance workspace is not connected to its owner-scoped snapshot RPC.");
  for (const removed of ["Refunds", "refundForm", "finance_request_refund", "finance_approve_refund", "paymentSelect"]) {
    assert(!financeHtml.includes(removed), "Finance workspace still exposes customer-sale payment/refund control: " + removed);
  }
  await page.goto(liveUrl("/finance.html"), { waitUntil: "domcontentloaded" });
  await page.waitForTimeout(1500);
  assert(page.url().includes("/login.html"), "Unauthenticated finance access did not redirect to login.");
  assert.equal(pageErrors.length, 0, "Unexpected JavaScript errors before storefront test: " + pageErrors.join(" | "));

  // Public storefront: verify the real Supabase-backed catalogue and cart.
  const storeResponse = await page.goto(
    liveUrl(`/store.html?shop=${encodeURIComponent(shopSlug)}`),
    { waitUntil: "domcontentloaded" }
  );
  assert(storeResponse?.ok(), "Storefront HTTP response was not successful.");
  await page.locator("#storeContent").waitFor({ state: "visible", timeout: 60000 });

  const shopName = (await page.locator("#shopName").innerText()).trim();
  assert(shopName.length > 0, "Public shop name is empty.");

  // Verify the deployed guest-order Edge Function is reachable from the storefront origin.
  const edgeHealth = await page.evaluate(async () => {
    const response = await fetch("https://mrtfagryspzupulbutra.supabase.co/functions/v1/public-order", {
      method: "POST",
      headers: {
        "apikey": "sb_publishable_K8BBuF6ZJgqDpha-ItDSOg_L13kax0b",
        "Authorization": "Bearer sb_publishable_K8BBuF6ZJgqDpha-ItDSOg_L13kax0b",
        "Content-Type": "application/json"
      },
      body: JSON.stringify({
        p_shop_id: crypto.randomUUID(),
        p_customer_name: "Automated Smoke Test",
        p_customer_phone: "255712345678",
        p_delivery_note: null,
        p_items: [],
        p_request_id: crypto.randomUUID()
      })
    });
    return { status: response.status, body: await response.json() };
  });
  assert.equal(edgeHealth.status, 400, "Public order Edge Function did not reach the expected database validation response.");
  assert(
    !/rate limit|temporarily unavailable|unable to verify/i.test(edgeHealth.body.error || ""),
    "Public order Edge Function failed before completing its rate-limit check: " + JSON.stringify(edgeHealth.body)
  );

  const products = page.locator("#productGrid .product");
  await products.first().waitFor({ state: "visible", timeout: 60000 });
  const productName = (await products.first().locator("h3").innerText()).trim();
  assert(productName.length > 0, "First catalogue product has no name.");
  await assertAccessible(page, "Public storefront");

  // When another catalogue page is available, load it and verify stable unique products.
  const moreProducts = page.locator("#loadMoreProducts");
  if (await moreProducts.isVisible()) {
    const beforeIds = await products.evaluateAll(cards => cards.map(card => card.dataset.productId));
    await moreProducts.click();
    await page.waitForFunction(
      before => document.querySelectorAll("#productGrid .product").length > before ||
        document.querySelector("#loadMoreProducts").hidden,
      beforeIds.length
    );
    const afterIds = await products.evaluateAll(cards => cards.map(card => card.dataset.productId));
    assert.equal(new Set(afterIds).size, afterIds.length, "Product pagination produced duplicate product cards.");
    assert(afterIds.length >= beforeIds.length, "Loading another catalogue page removed existing products.");
  }

  await products.first().locator("button").click();
  const cartRow = page.locator("#cartItems .cart-row").first();
  await cartRow.waitFor({ state: "visible" });
  assert(
    (await page.locator("#cartItems").innerText()).includes(productName),
    "Adding a product did not update the cart."
  );

  // Quantity changes must update the cart and remove the row at zero.
  await cartRow.locator(".qty button").nth(1).click();
  assert.equal((await cartRow.locator(".qty b").innerText()).trim(), "2");
  await cartRow.locator(".qty button").nth(0).click();
  assert.equal((await cartRow.locator(".qty b").innerText()).trim(), "1");
  await cartRow.locator(".qty button").nth(0).click();
  await page.locator("#cartItems .cart-row").waitFor({ state: "detached" });

  // Client-side phone validation must stop invalid orders before any RPC call.
  await products.first().locator("button").click();
  await page.locator("#customerName").fill("Browser Test");
  await page.locator("#customerPhone").fill("invalid-abc12");
  await page.locator("#placeOrder").click();
  await page.waitForFunction(() => document.querySelector("#orderMessage")?.textContent.includes("Weka namba halali"));

  await page.locator("#languageBtn").click();
  assert.equal((await page.locator("#cartTitle").innerText()).trim(), "Your cart");
  await page.locator("#search").fill(productName);
  assert((await products.count()) >= 1, "Catalogue search hid the matching product.");

  const accessibility = await new AxeBuilder({ page })
    .withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa"])
    .analyze();
  assert.equal(
    accessibility.violations.length,
    0,
    "Storefront accessibility violations: " +
      JSON.stringify(accessibility.violations.map(v => ({
        id: v.id,
        impact: v.impact,
        nodes: v.nodes.map(node => ({ target: node.target, html: node.html, summary: node.failureSummary }))
      })))
  );

  const whatsappMessageCheck = await page.evaluate(() => {
    const previousProducts = products;
    const previousShop = shop;
    const previousLanguage = language;
    try {
      shop = { shop_name: "DBS Long Order Test" };
      language = "en";
      products = Array.from({ length: 100 }, (_, index) => ({
        id: `test-product-${index}`,
        name: `Long product name ${index} ${"description ".repeat(5)}`
      }));
      const message = buildWhatsAppMessage(
        products.map(product => ({ product_id: product.id, quantity: 10000 })),
        {
          total_amount: "999999999999.99",
          currency: "TZS",
          order_reference: "DBS-20261213-1234567890ABCDEF"
        },
        "Customer ".repeat(10),
        "0761708986",
        "Delivery note ".repeat(40)
      );
      return {
        encodedLength: encodeURIComponent(message).length,
        includesOmissionNotice: message.includes("more items are saved"),
        includesOrderReference: message.includes("DBS-20261213-1234567890ABCDEF")
      };
    } finally {
      products = previousProducts;
      shop = previousShop;
      language = previousLanguage;
    }
  });
  assert(whatsappMessageCheck.encodedLength <= 1750, "WhatsApp order text exceeds safe URL length.");
  assert(whatsappMessageCheck.includesOmissionNotice, "Long WhatsApp order omitted items without a notice.");
  assert(whatsappMessageCheck.includesOrderReference, "WhatsApp order text lost its order reference.");

  // An unknown shop slug must show a clear not-found state without a JS error.
  await page.goto(liveUrl("/store.html?shop=dbs-smoke-shop-does-not-exist"), { waitUntil: "domcontentloaded" });
  await page.locator("#notFound").waitFor({ state: "visible", timeout: 30000 });

  // Mobile-first check: the live storefront must fit a narrow phone viewport.
  const mobilePage = await context.newPage();
  mobilePage.on("pageerror", error => pageErrors.push(error.message));
  await mobilePage.setViewportSize({ width: 390, height: 844 });
  await mobilePage.goto(
    liveUrl(`/store.html?shop=${encodeURIComponent(shopSlug)}`),
    { waitUntil: "domcontentloaded" }
  );
  await mobilePage.locator("#storeContent").waitFor({ state: "visible", timeout: 60000 });
  const mobileLayout = await mobilePage.evaluate(() => ({
    viewport: document.documentElement.clientWidth,
    document: document.documentElement.scrollWidth
  }));
  assert(
    mobileLayout.document <= mobileLayout.viewport + 1,
    `Mobile storefront overflows horizontally: ${JSON.stringify(mobileLayout)}`
  );
  await mobilePage.locator("#productGrid .product").first().locator("button").click();
  await mobilePage.locator("#cartItems .cart-row").waitFor({ state: "visible" });
  await mobilePage.close();

  // If session storage is unavailable, checkout must fail closed before the order RPC.
  const storageFailurePage = await context.newPage();
  const orderRpcRequests = [];
  storageFailurePage.on("request", request => {
    if (request.url().includes("/functions/v1/public-order")) orderRpcRequests.push(request.url());
  });
  await storageFailurePage.addInitScript(() => {
    const originalSetItem = Storage.prototype.setItem;
    Storage.prototype.setItem = function (key, value) {
      if (String(key).startsWith("dbs.pendingOrder.")) {
        throw new DOMException("Storage unavailable for smoke test", "QuotaExceededError");
      }
      return originalSetItem.call(this, key, value);
    };
  });
  await storageFailurePage.goto(
    `${baseUrl}/store.html?shop=${encodeURIComponent(shopSlug)}`,
    { waitUntil: "domcontentloaded" }
  );
  await storageFailurePage.locator("#storeContent").waitFor({ state: "visible", timeout: 60000 });
  await storageFailurePage.locator("#productGrid .product").first().locator("button").click();
  await storageFailurePage.locator("#customerName").fill("Browser Test");
  await storageFailurePage.locator("#customerPhone").fill("0761708986");
  await storageFailurePage.locator("#placeOrder").click();
  await storageFailurePage.waitForFunction(() => {
    const message = document.querySelector("#orderMessage")?.textContent || "";
    return message.includes("Kifaa hiki hakiwezi") || message.includes("cannot safely identify a retry");
  });
  assert.equal(orderRpcRequests.length, 0, "Checkout called the public order endpoint without a persisted retry key.");
  await storageFailurePage.close();

  // Platform Admin Console must not reveal metrics or admin panels without an authenticated session.
  await page.goto(liveUrl("/platform-admin.html"), { waitUntil: "domcontentloaded" });
  await page.locator("#signIn").waitFor({ state: "visible", timeout: 15000 });
  assert.equal(await page.locator("#adminPanel").isVisible(), false,
    "Platform Admin metrics were visible without an authenticated session.");
  assert.equal(await page.locator("#deniedPanel").isVisible(), false,
    "Admin denial state should wait for server-side authorization.");
  await assertAccessible(page, "Unauthenticated Platform Admin Console");

  // Authentication UI: verify bilingual recovery entry and password policy UX.
  await page.goto(liveUrl("/login.html"), { waitUntil: "domcontentloaded" });
  await page.locator("#authForm").waitFor({ state: "visible" });
  await assertAccessible(page, "Seller login and registration page");
  assert.equal(await page.locator("#password").evaluate(input => input.minLength), 6);
  await page.locator("#switchBtn").click();
  assert.equal(await page.locator("#password").evaluate(input => input.minLength), 8);
  await page.locator("#switchBtn").click();
  await page.locator("#forgotPasswordBtn").click();
  await page.locator("#recoveryRequestPanel").waitFor({ state: "visible" });

  // Protected seller pages must send unauthenticated visitors to sign-in.
  await page.goto(liveUrl("/dashboard.html"), { waitUntil: "domcontentloaded" });
  await page.waitForURL(/login\.html/, { timeout: 15000 });
  await page.goto(liveUrl("/orders.html"), { waitUntil: "domcontentloaded" });
  await page.waitForURL(/login\.html/, { timeout: 15000 });
  await page.goto(liveUrl("/whatsapp-manager.html"), { waitUntil: "domcontentloaded" });
  await page.waitForURL(/login\.html/, { timeout: 15000 });

  // Seller dashboard pagination UI with a deterministic mocked Supabase response.
  const dashboardPage = await context.newPage();
  dashboardPage.on("pageerror", error => pageErrors.push(error.message));
  await dashboardPage.route("**/npm/@supabase/supabase-js@2.120.0*", route => route.abort());
  await dashboardPage.addInitScript(() => {
    localStorage.setItem("dbs-language", "sw");
    const fakeShop = {
      id: "00000000-0000-4000-8000-000000000001",
      owner_id: "00000000-0000-4000-8000-000000000002",
      shop_name: "DBS Pagination Test",
      slug: "dbs-pagination-test",
      phone_whatsapp: "255712345678",
      currency: "TZS",
      description: "",
      address: ""
    };
    window.__dbsProductRanges = [];
    window.__dbsProductQueries = 0;
    const fakeProducts = Array.from({ length: 123 }, (_, index) => ({
      id: `00000000-0000-4000-8000-${String(index + 1).padStart(12, "0")}`,
      shop_id: fakeShop.id,
      name: `Pagination Product ${index + 1}`,
      description: "Mock product",
      price: 1000 + index,
      image_url: null,
      is_available: true,
      created_at: new Date(1700000000000 - index * 1000).toISOString()
    }));
    window.supabase = {
      createClient: () => ({
        auth: {
          getUser: async () => ({ data: { user: { id: fakeShop.owner_id } }, error: null }),
          signOut: async () => ({ error: null })
        },
        from: table => {
          const filters = [];
          let start = 0;
          let end = 999999;
          const query = {
            select: () => query,
            eq: (column, value) => { filters.push([column, value]); return query; },
            order: () => query,
            range: (from, to) => { start = from; end = to; return query; },
            maybeSingle: async () => ({ data: fakeShop, error: null }),
            then: (resolve, reject) => {
              let result;
              if (table === "products") {
                const rows = fakeProducts.filter(row => filters.every(([key, value]) => row[key] === value));
                result = { data: rows.slice(start, end + 1), count: rows.length, error: null };
              } else {
                result = { data: null, count: 7, error: null };
              }
              return Promise.resolve(result).then(resolve, reject);
            }
          };
          return query;
        }
      })
    };
  });
  await dashboardPage.goto(liveUrl("/dashboard.html"), { waitUntil: "domcontentloaded" });
  await dashboardPage.locator("#productList .product-item").nth(49).waitFor({ state: "visible" });
  await assertAccessible(dashboardPage, "Authenticated seller dashboard");
  assert.equal((await dashboardPage.locator("#productList .product-item").count()), 50);
  assert.equal((await dashboardPage.locator("#productCount").innerText()).trim(), "123");
  const sellerLoadMore = dashboardPage.locator("#loadMoreProducts");
  await sellerLoadMore.click();
  await dashboardPage.locator("#productList .product-item").nth(99).waitFor({ state: "visible" });
  assert.equal((await dashboardPage.locator("#productList .product-item").count()), 100);
await sellerLoadMore.click();
  await dashboardPage.locator("#productList .product-item").nth(122).waitFor({ state: "visible" });
  assert.equal((await dashboardPage.locator("#productList .product-item").count()), 123);
  await dashboardPage.locator("#language").selectOption("en");
  await dashboardPage.locator("#productList .product-item").nth(49).waitFor({ state: "visible" });
  assert(await sellerLoadMore.isVisible(), "Language change did not reset seller pagination.");
  assert.equal((await sellerLoadMore.innerText()).trim(), "Load more products");

  // Reload every page after the language change resets the visible page size.
  while (await sellerLoadMore.isVisible()) {
    const beforeCount = await dashboardPage.locator("#productList .product-item").count();
    await sellerLoadMore.click();
    await dashboardPage.waitForFunction(
      before => document.querySelectorAll("#productList .product-item").length > before ||
        document.querySelector("#loadMoreProducts").hidden,
      beforeCount
    );
  }
  assert.equal((await dashboardPage.locator("#productList .product-item").count()), 123,
    "Seller pagination did not restore all products after changing language.");

  // Seller workspace must remain usable on a narrow phone viewport.
  await dashboardPage.setViewportSize({ width: 390, height: 844 });
  await dashboardPage.waitForTimeout(150);
  const sellerMobileLayout = await dashboardPage.evaluate(() => ({
    viewport: document.documentElement.clientWidth,
    document: document.documentElement.scrollWidth,
    navigationVisible: [...document.querySelectorAll(".side-nav .nav-link")]
      .every(link => link.getBoundingClientRect().height > 0),
    productCards: document.querySelectorAll("#productList .product-item").length
  }));
  assert(
    sellerMobileLayout.document <= sellerMobileLayout.viewport + 1,
    "Seller dashboard overflows horizontally on mobile: " + JSON.stringify(sellerMobileLayout)
  );
  assert(sellerMobileLayout.navigationVisible, "Seller dashboard navigation is hidden on mobile.");
  assert.equal(sellerMobileLayout.productCards, 123, "Mobile layout lost loaded seller products.");
  await dashboardPage.close();

  assert.deepEqual(pageErrors, [], `Browser JavaScript errors: ${pageErrors.join("; ")}`);
  console.log("PASS: storefront catalogue, cart quantity changes, invalid-phone rejection, search, language, unknown-shop handling, 390px mobile layout, auth recovery, password UX, and seller-route protection, and 123-product seller pagination.");
} finally {
  await browser.close();
}
