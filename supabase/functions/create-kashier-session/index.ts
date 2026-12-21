import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const cors = (origin: string) => ({
  "Access-Control-Allow-Origin": origin || Deno.env.get("APP_ORIGIN") || "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Vary": "Origin",
});

const json = (body: unknown, status = 200, origin = "") =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...cors(origin), "Content-Type": "application/json", "Cache-Control": "no-store" },
  });

Deno.serve(async (req) => {
  const origin = req.headers.get("origin") || "";
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors(origin) });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405, origin);

  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const rawAppOrigin = (Deno.env.get("APP_ORIGIN") || "").replace(/\/$/, "");
  const appOrigin = rawAppOrigin || origin.replace(/\/$/, "");

  const merchantId = Deno.env.get("KASHIER_MERCHANT_ID");
  const apiKey = Deno.env.get("KASHIER_API_KEY");
  const secretKey = Deno.env.get("KASHIER_SECRET_KEY");
  const mode = (Deno.env.get("KASHIER_MODE") || "test").toLowerCase() === "live" ? "live" : "test";
  const kashierApiBase = mode === "live" ? "https://api.kashier.io" : "https://test-api.kashier.io";

  if (!merchantId || !apiKey || !secretKey) {
    return json(
      { error: "Kashier payment credentials are not configured yet. Set KASHIER_MERCHANT_ID, KASHIER_API_KEY, and KASHIER_SECRET_KEY in Supabase Edge Function secrets." },
      503,
      origin,
    );
  }

  if (!appOrigin) {
    return json({ error: "APP_ORIGIN is not configured for payment redirects." }, 503, origin);
  }

  const authorization = req.headers.get("authorization") || "";
  const bearer = authorization.match(/^Bearer\s+(.+)$/i)?.[1];
  if (!bearer) return json({ error: "Sign in with your university account to continue." }, 401, origin);

  const authClient = createClient(supabaseUrl, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: authData, error: authError } = await authClient.auth.getUser(bearer);
  const user = authData?.user;
  if (
    authError ||
    !user ||
    !user.email ||
    !user.email.toLowerCase().endsWith("@zewailcity.edu.eg") ||
    !user.email_confirmed_at
  ) {
    return json({ error: "A verified Zewail City student account is required." }, 401, origin);
  }

  const service = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: profile, error: profileError } = await service
    .from("student_profiles")
    .select("full_name,university_email,phone_number,dorm_class,approval_status,approved_at")
    .eq("user_id", user.id)
    .maybeSingle();

  if (
    profileError ||
    !profile ||
    !profile.approved_at ||
    profile.university_email.toLowerCase() !== user.email.toLowerCase()
  ) {
    return json({ error: "Your student account must be approved by the dorm supervisor before payment." }, 403, origin);
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid request." }, 400, origin);
  }

  const kind = body.kind === "ticket" || body.kind === "wallet_topup" ? body.kind : null;
  const paymentMethod = body.paymentMethod === "card" || body.paymentMethod === "wallet" ? body.paymentMethod : null;
  const idempotencyKey =
    typeof body.idempotencyKey === "string" && /^[0-9a-f-]{36}$/i.test(body.idempotencyKey)
      ? body.idempotencyKey
      : null;

  if (!kind || !paymentMethod || !idempotencyKey) {
    return json({ error: "Payment details are incomplete." }, 400, origin);
  }

  const amountCents = kind === "wallet_topup" && Number.isInteger(body.amountCents) ? Number(body.amountCents) : null;
  const machineKey = kind === "ticket" && typeof body.machineKey === "string" ? body.machineKey : null;
  const slotStart = kind === "ticket" && typeof body.slotStart === "string" ? body.slotStart : null;

  const { data: started, error: startError } = await service.rpc("begin_payment_attempt", {
    p_user_id: user.id,
    p_idempotency_key: idempotencyKey,
    p_kind: kind,
    p_payment_method: paymentMethod,
    p_amount_cents: amountCents,
    p_machine_key: machineKey,
    p_slot_start: slotStart,
  });

  if (startError || !started) {
    const detail = startError?.message || "";
    const message = detail.includes("selected slot")
      ? "That machine slot is no longer available. Choose another time."
      : "Could not reserve this payment. Review the details and try again.";
    return json({ error: message }, 409, origin);
  }

  if (started.status !== "pending") {
    return json({ error: "This payment attempt is no longer active." }, 409, origin);
  }

  if (started.kashier_session_url) {
    return json(
      {
        checkoutUrl: started.kashier_session_url,
        reference: started.reference,
        provider: "kashier",
        mode,
      },
      200,
      origin,
    );
  }

  if (started.reused) {
    return json({ error: "This payment is already being prepared. Check its status before trying again." }, 409, origin);
  }

  const amountEgp = (Number(started.amount_cents) / 100).toFixed(2);
  const webhookUrl = supabaseUrl.replace(/\/$/, "") + "/functions/v1/kashier-webhook";
  const isLocalOrigin = /^https?:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/i.test(origin);
  const redirectBase = (mode === "test" && isLocalOrigin) ? origin : (appOrigin || origin);
  const redirectUrl = new URL(redirectBase.replace(/\/$/, "") + "/payment-result.html");
  redirectUrl.searchParams.set("reference", String(started.reference));
  const expireAt = new Date(Date.now() + 15 * 60 * 1000).toISOString();

  const description = kind === "ticket" ? "Zewail City dorm laundry ticket" : "Student wallet top-up";
  const payload = {
    expireAt,
    maxFailureAttempts: 3,
    paymentType: "credit",
    amount: amountEgp,
    currency: "EGP",
    order: String(started.reference),
    merchantId,
    merchantRedirect: redirectUrl.toString(),
    serverWebhook: webhookUrl,
    display: "en",
    type: "one-time",
    allowedMethods: paymentMethod === "wallet" ? "wallet" : "card",
    defaultMethod: paymentMethod === "wallet" ? "wallet" : "card",
    redirectMethod: "get",
    iframeBackgroundColor: "#FFFFFF",
    failureRedirect: true,
    enable3DS: true,
    description,
    customer: {
      email: profile.university_email,
      reference: user.id,
    },
    metaData: {
      app: "zc-dorm-laundry",
      kind,
      reference: String(started.reference),
    },
  };

  try {
    const response = await fetch(`${kashierApiBase}/v3/payment/sessions`, {
      method: "POST",
      headers: {
        "Authorization": secretKey,
        "api-key": apiKey,
        "Content-Type": "application/json",
      },
      body: JSON.stringify(payload),
    });

    const data = await response.json().catch(() => ({}));
    const sessionUrl: string | undefined = data?.sessionUrl || data?.response?.sessionUrl;
    const sessionId: string = String(data?._id || data?.response?._id || "");

    if (!response.ok || !sessionUrl) {
      await service.rpc("fail_payment_attempt", { p_reference: started.reference });
      console.error("Kashier session rejected:", response.status, data?.message || data?.status || "");
      return json({ error: "Kashier could not start checkout. No payment was taken." }, 502, origin);
    }

    const { error: attachError } = await service.rpc("attach_kashier_session", {
      p_reference: started.reference,
      p_session_id: sessionId,
      p_session_url: sessionUrl,
    });

    if (attachError) {
      await service.rpc("fail_payment_attempt", { p_reference: started.reference });
      return json({ error: "Could not safely save the payment session. No checkout was opened." }, 503, origin);
    }

    return json(
      {
        checkoutUrl: sessionUrl,
        reference: started.reference,
        provider: "kashier",
        mode,
      },
      200,
      origin,
    );
  } catch (error) {
    await service.rpc("fail_payment_attempt", { p_reference: started.reference });
    console.error("Kashier checkout initialization failed:", error instanceof Error ? error.message : "unknown");
    return json({ error: "Payment service is temporarily unavailable. No payment was taken." }, 502, origin);
  }
});
