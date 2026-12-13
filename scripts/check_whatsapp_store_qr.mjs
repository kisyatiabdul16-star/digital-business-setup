import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const html = await readFile(new URL("../whatsapp-manager.html", import.meta.url), "utf8");

for (const expected of [
  'id="metaQrPrint"',
  'id="metaQrCode"',
  'id="metaQrShopName"',
  'id="downloadMetaQr"',
  'id="printMetaQr"',
  'id="metaQrStatus"',
  "https://cdnjs.cloudflare.com/ajax/libs/qrcodejs/1.0.0/qrcode.min.js",
  'integrity="sha512-CNgIRecGo7nphbeZ04Sc13ka07paqdeTu0WR1IM4kNcpmBAUSHSQX0FslNhTDadL4O5SAGapGt4FodqL8My0mA=="',
  'crossorigin="anonymous"',
  'referrerpolicy="no-referrer"',
  'text:currentCustomerLink,width:240,height:240',
  'correctLevel:QRCode.CorrectLevel.M',
  'connection.display_phone_number',
  'function renderMetaShareLink(connection)',
  'window.print()',
  'link.download=safeName+"-whatsapp-qr.png"',
  '@media print',
  'visibility:hidden!important',
]) {
  assert.ok(html.includes(expected), `Missing WhatsApp QR feature: ${expected}`);
}

assert.ok(
  html.indexOf('id="metaQrPrint"') > html.indexOf('id="metaSharePanel"'),
  "The QR must be rendered inside the linked shop's share panel.",
);
assert.ok(
  html.includes('$("metaQrCode").textContent="";'),
  "The QR container must be cleared before regenerating to avoid duplicate codes.",
);

console.log("WhatsApp store QR checks passed.");
