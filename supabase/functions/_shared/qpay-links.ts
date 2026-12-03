// Schemes confirmed in Staging invoices returned by the gateway.
const bankSchemes = new Set([
  "ard:", "arig:", "bogdbank:", "capitronbank:", "ckbank:", "hipay:", "khanbank:",
  "mbank:", "monpay:", "most:", "nibank:", "pass:", "payon:", "qpaywallet:",
  "socialpay-payment:", "sono:", "statebankmongolia:", "tdbbankv2:", "tdbwallet:",
  "tino:", "toki:", "transbank:", "xacbank:",
]);

function parseLink(value: unknown): URL | undefined {
  if (typeof value !== "string" || value.length > 8192 || !/^[a-z][a-z0-9+.-]*:\/\//i.test(value) || /[\s\\]/.test(value)) return;
  try {
    const url = new URL(value);
    if (!url.username && !url.password) return url;
  } catch { /* Ignore malformed gateway links. */ }
}

export function safeQPayWebLink(value: unknown): string | undefined {
  const url = parseLink(value);
  if (url?.protocol === "https:" && (url.hostname === "qpay.mn" || url.hostname.endsWith(".qpay.mn")) && !url.port) return url.href;
}

export function safeBankLink(value: unknown): string | undefined {
  const url = parseLink(value);
  if (url && bankSchemes.has(url.protocol)) return url.href;
  return safeQPayWebLink(value);
}

export function safeBankLogo(value: unknown): string | undefined {
  if (typeof value !== "string" || value.length > 2048) return;
  const url = parseLink(value);
  if (url && ["https://qpay.mn", "https://s3.qpay.mn"].includes(url.origin)) return url.href;
}
