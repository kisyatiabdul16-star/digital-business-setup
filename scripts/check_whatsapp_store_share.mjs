import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const html = await readFile(new URL("../whatsapp-manager.html", import.meta.url), "utf8");

assert.match(html, /id="metaSharePanel"/);
assert.match(html, /id="metaCustomerLink"/);
assert.match(html, /id="metaCustomerLinkInput"/);
assert.match(html, /function renderMetaShareLink\(connection\)/);
assert.match(html, /connection\.display_phone_number/);
assert.match(html, /replace\(\/\[\^0-9\]\/g,""\)/);
assert.match(html, /https:\/\/wa\.me\//);
assert.match(html, /encodeURIComponent\("Habari, naomba kuona katalogi ya bidhaa\."/);
assert.match(html, /navigator\.clipboard\.writeText\(currentCustomerLink\)/);
assert.match(html, /navigator\.share\(/);
assert.match(html, /rel="noopener noreferrer"/);
assert.match(html, /role="status" aria-live="polite"/);

console.log("WhatsApp store share-link checks passed.");
