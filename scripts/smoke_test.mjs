import assert from "node:assert/strict";
import { chromium } from "playwright";
import AxeBuilder from "@axe-core/playwright";

const baseUrl = "https://kisyatiabdul16-star.github.io/digital-business-setup";
const shopSlug = process.env.DBS_SMOKE_SHOP_SLUG || "khan-test-store-36a2d1a6";
const browser = await chromium.launch({ headless: true });
const context = await browser.newContext();
const pageErrors = [];
const page = await context.newPage();

page.on("pageerror", error => pageErrors.push(error.message));

try {
  // Public storefront: verify the real Supabase-backed catalogue and cart.
  const storeResponse = await page.goto(
    `${baseUrl}/store.html?shop=${encodeURIComponent(shopSlug)}`,
    { waitUntil: "domcontentloaded" }
  );
  assert(storeResponse?.ok(), "Storefront HTTP response was not successful.");
  await page.locator("#storeContent").waitFor({ state: "visible", timeout: 60000 });

  const shopName = (await page.locator("#shopName").innerText()).trim();
  assert(shopName.length > 0, "Public shop name is empty.");

  const products = page.locator("#productGrid .product");
  await products.first().waitFor({ state: "visible", timeout: 60000 });
  const productName = (await products.first().locator("h3").innerText()).trim();
  assert(productName.length > 0, "First catalogue product has no name.");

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
  await page.goto(`${baseUrl}/store.html?shop=dbs-smoke-shop-does-not-exist`, { waitUntil: "domcontentloaded" });
  await page.locator("#notFound").waitFor({ state: "visible", timeout: 30000 });

  // Mobile-first check: the live storefront must fit a narrow phone viewport.
  const mobilePage = await context.newPage();
  mobilePage.on("pageerror", error => pageErrors.push(error.message));
  await mobilePage.setViewportSize({ width: 390, height: 844 });
  await mobilePage.goto(
    `${baseUrl}/store.html?shop=${encodeURIComponent(shopSlug)}`,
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
    if (request.url().includes("/rest/v1/rpc/create_public_order")) orderRpcRequests.push(request.url());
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
  assert.equal(orderRpcRequests.length, 0, "Checkout called the order RPC without a persisted retry key.");
  await storageFailurePage.close();

  // Authentication UI: verify bilingual recovery entry and password policy UX.
  await page.goto(`${baseUrl}/index.html`, { waitUntil: "domcontentloaded" });
  await page.locator("#authForm").waitFor({ state: "visible" });
  assert.equal(await page.locator("#password").evaluate(input => input.minLength), 6);
  await page.locator("#switchBtn").click();
  assert.equal(await page.locator("#password").evaluate(input => input.minLength), 8);
  await page.locator("#switchBtn").click();
  await page.locator("#forgotPasswordBtn").click();
  await page.locator("#recoveryRequestPanel").waitFor({ state: "visible" });

  // Protected seller pages must send unauthenticated visitors to sign-in.
  await page.goto(`${baseUrl}/dashboard.html`, { waitUntil: "domcontentloaded" });
  await page.waitForURL(/index\.html/, { timeout: 15000 });
  await page.goto(`${baseUrl}/orders.html`, { waitUntil: "domcontentloaded" });
  await page.waitForURL(/index\.html/, { timeout: 15000 });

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
          if (table === "products") window.__dbsProductQueries++;
          const filters = [];
          let start = 0;
          let end = 999999;
          const query = {
            select: () => query,
            eq: (column, value) => { filters.push([column, value]); return query; },
            order: () => query,
            range: (from, to) => { start = from; end = to; if (table === "products") window.__dbsProductRanges.push([from, to]); return query; },
            maybeSingle: async () => ({ data: fakeShop, error: null }),
            then: (resolve, reject) => {
              let result;
              if (table === "products") {
                const rows = fakeProducts.filter(row => filters.every(([key, value]) => row[key] === value));
                result = { data: rows.slice(start, end + 1), count: rows.length, error: null };
                window.__dbsProductResults.push({ start, end, rows: result.data.length, count: result.count, filters: [...filters] });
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
  await dashboardPage.goto(`${baseUrl}/dashboard.html`, { waitUntil: "domcontentloaded" });
  await dashboardPage.locator("#productList .product-item").nth(49).waitFor({ state: "visible" });
  assert.equal((await dashboardPage.locator("#productList .product-item").count()), 50);
  assert.equal((await dashboardPage.locator("#productCount").innerText()).trim(), "123");
  const sellerLoadMore = dashboardPage.locator("#loadMoreProducts");
  await sellerLoadMore.evaluate(button => {
    window.__dbsLoadMoreClicks = 0;
    button.addEventListener("click", () => window.__dbsLoadMoreClicks++, { once: true });
  });
  const paginationBefore = await dashboardPage.evaluate(() => ({
    offset: productsOffset,
    loading: productsLoading,
    hasMore: productsHasMore,
    failed: productsLoadFailed,
    disabled: document.querySelector("#loadMoreProducts").disabled,
    hidden: document.querySelector("#loadMoreProducts").hidden
  }));
  await sellerLoadMore.click();
  await dashboardPage.waitForFunction(() => !productsLoading, null, { timeout: 20000 });
  const paginationAfter = await dashboardPage.evaluate(() => ({
    offset: productsOffset,
    loading: productsLoading,
    hasMore: productsHasMore,
    failed: productsLoadFailed,
    count: document.querySelectorAll("#productList .product-item").length,
    message: document.querySelector("#productMessage")?.textContent,
    disabled: document.querySelector("#loadMoreProducts").disabled,
    hidden: document.querySelector("#loadMoreProducts").hidden,
    buttonText: document.querySelector("#loadMoreProducts").textContent,
    clicks: window.__dbsLoadMoreClicks,
    productQueries: window.__dbsProductQueries,
    ranges: window.__dbsProductRanges,
    results: window.__dbsProductResults,
    shopLoaded: Boolean(existingShop),
    loadProductsType: typeof loadProducts
  }));
  assert.equal(paginationAfter.count, 100, `Seller page 2 failed. Before: ${JSON.stringify(paginationBefore)} After: ${JSON.stringify(paginationAfter)} Page errors: ${pageErrors.join("; ")}`);
  await sellerLoadMore.click();
  await dashboardPage.locator("#productList .product-item").nth(122).waitFor({ state: "visible" });
  assert.equal((await dashboardPage.locator("#productList .product-item").count()), 123);
  await dashboardPage.locator("#language").selectOption("en");
  await dashboardPage.locator("#productList .product-item").nth(49).waitFor({ state: "visible" });
  assert(await sellerLoadMore.isVisible(), "Language change did not reset seller pagination.");
  assert.equal((await sellerLoadMore.innerText()).trim(), "Load more products");
  await dashboardPage.close();

  assert.deepEqual(pageErrors, [], `Browser JavaScript errors: ${pageErrors.join("; ")}`);
  console.log("PASS: storefront catalogue, cart quantity changes, invalid-phone rejection, search, language, unknown-shop handling, 390px mobile layout, auth recovery, password UX, and seller-route protection, and 123-product seller pagination.");
} finally {
  await browser.close();
}
