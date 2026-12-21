import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

function equalHex(a: string, b: string) {
  const left = a.trim().toLowerCase();
  const right = b.trim().toLowerCase();
  if (!left || left.length !== right.length) return false;
  let mismatch = 0;
  for (let i = 0; i < left.length; i++) mismatch |= left.charCodeAt(i) ^ right.charCodeAt(i);
  return mismatch === 0;
}

function strictEncode(value: string) {
  return encodeURIComponent(value).replace(/[!'()*]/g, (c) => "%" + c.charCodeAt(0).toString(16).toUpperCase());
}

function serializeSignatureObject(data: Record<string, unknown>, signatureKeys: string[]) {
  const sortedKeys = [...signatureKeys].filter((k) => typeof k === "string" && k.length > 0).sort();
  const parts: string[] = [];
  for (const key of sortedKeys) {
    const val = data[key];
    if (val === undefined) continue;
    if (val === null) {
      parts.push(strictEncode(key));
    } else if (Array.isArray(val)) {
      for (const item of val) {
        parts.push(`${strictEncode(key)}=${strictEncode(String(item))}`);
      }
    } else {
      parts.push(`${strictEncode(key)}=${strictEncode(String(val))}`);
    }
  }
  return parts.join("&");
}

async function signHmacSha256(value: string, key: string) {
  const cryptoKey = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(key),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("HMAC", cryptoKey, new TextEncoder().encode(value));
  return [...new Uint8Array(signature)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function parseAmountToCents(raw: unknown): number | null {
  if (raw === null || raw === undefined) return null;
  const text = String(raw).trim();
  if (!/^\d+(\.\d{1,2})?$/.test(text)) return null;
  const num = Number(text);
  if (!Number.isFinite(num) || num <= 0) return null;
  return Math.round(num * 100);
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });

  const apiKey = Deno.env.get("KASHIER_API_KEY");
  const expectedMerchantId = Deno.env.get("KASHIER_MERCHANT_ID");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");

  if (!apiKey || !supabaseUrl || !serviceKey) {
    return new Response("Webhook unavailable", { status: 503 });
  }

  let body: Record<string, any>;
  try {
    body = await req.json();
  } catch {
    return new Response("Invalid callback", { status: 400 });
  }

  const event = String(body.event || "").toLowerCase();
  const data = (body.data && typeof body.data === "object" ? body.data : null) as Record<string, unknown> | null;
  const providedSignature = req.headers.get("x-kashier-signature") || "";

  if (!data || !providedSignature || !Array.isArray(data.signatureKeys) || data.signatureKeys.length === 0) {
    return new Response("Invalid callback signature data", { status: 400 });
  }

  const signatureKeys = data.signatureKeys.map((k) => String(k));
  const payloadToSign = serializeSignatureObject(data, signatureKeys);
  const expectedSignature = await signHmacSha256(payloadToSign, apiKey);

  if (!equalHex(providedSignature, expectedSignature)) {
    console.error("Kashier webhook signature mismatch");
    return new Response("Invalid signature", { status: 401 });
  }

  if (expectedMerchantId && data.merchantId && String(data.merchantId) !== expectedMerchantId) {
    console.error("Kashier webhook merchantId mismatch");
    return new Response("Unexpected merchant", { status: 400 });
  }

  // Acknowledge non-payment events (e.g., refund/transfer/test pings) cleanly after signature validation.
  if (event && event !== "pay") {
    return Response.json({ received: true, ignored: true, event }, { status: 200 });
  }

  // Ensure critical transaction fields were actually included in the signed key list.
  const requiredSigned = ["amount", "currency", "merchantOrderId"];
  const hasAllRequired = requiredSigned.every((k) => signatureKeys.includes(k));
  const hasStatusSigned = signatureKeys.includes("status") || signatureKeys.includes("paymentStatus");
  if (!hasAllRequired || !hasStatusSigned) {
    console.error("Kashier webhook missing required signed fields:", signatureKeys.join(","));
    return new Response("Incomplete signed payload", { status: 400 });
  }

  const reference = String(data.merchantOrderId || "").trim() || null;
  const orderId = String(data.orderId || data.kashierOrderId || data.orderReference || "").trim() || null;
  const transactionId = String(data.transactionId || data.orderReference || orderId || "").trim() || null;
  const amountCents = parseAmountToCents(data.amount);
  const currency = String(data.currency || "").trim().toUpperCase();
  const rawStatus = String(data.status ?? data.paymentStatus ?? "").trim().toUpperCase();

  if (!reference || amountCents === null || !currency) {
    return new Response("Missing transaction fields", { status: 400 });
  }

  // Only treat explicit SUCCESS as paid; keep pending/processing statuses open.
  if (rawStatus === "PENDING" || rawStatus === "PROCESSING" || rawStatus === "CREATED" || rawStatus === "INITIATED") {
    return Response.json({ received: true, status: "pending" }, { status: 200 });
  }

  const success = rawStatus === "SUCCESS" || rawStatus === "CAPTURED" || rawStatus === "PAID";
  const failed = ["FAILURE", "FAILED", "DECLINED", "CANCELLED", "CANCELED", "EXPIRED", "VOIDED", "ERROR"].includes(rawStatus);
  if (!success && !failed) {
    return Response.json({ received: true, ignored: true, status: rawStatus || "unknown" }, { status: 200 });
  }

  const service = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data: result, error } = await service.rpc("apply_kashier_callback", {
    p_reference: reference,
    p_order_id: orderId,
    p_transaction_id: transactionId,
    p_amount_cents: amountCents,
    p_currency: currency,
    p_success: success,
  });

  if (error) {
    console.error("Verified Kashier callback could not be applied:", error.message);
    return new Response("Payment update failed", { status: 500 });
  }

  return Response.json({ received: true, status: result?.status || "processed" }, { status: 200 });
});
