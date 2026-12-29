import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-device-key, x-device-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store",
};

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  if (req.method !== "POST") {
    return Response.json({ ok: false, error: "method_not_allowed" }, { status: 405, headers: corsHeaders });
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const deviceKey = req.headers.get("x-device-key")?.trim() || "";
  const deviceSecret = req.headers.get("x-device-secret")?.trim() || "";

  if (!supabaseUrl || !serviceKey) {
    return Response.json({ ok: false, error: "server_misconfigured" }, { status: 500, headers: corsHeaders });
  }

  if (!deviceKey || !deviceSecret || deviceSecret.length < 32) {
    return Response.json({ ok: false, error: "unauthorized" }, { status: 401, headers: corsHeaders });
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return Response.json({ ok: false, error: "invalid_json_body" }, { status: 400, headers: corsHeaders });
  }

  if (typeof body !== "object" || body === null) {
    return Response.json({ ok: false, error: "invalid_json_body" }, { status: 400, headers: corsHeaders });
  }

  const bootId = typeof body.boot_id === "string" ? body.boot_id.trim() : "";
  const seq = typeof body.seq === "number" && Number.isInteger(body.seq) ? body.seq : null;
  const eventType = typeof body.event_type === "string" ? body.event_type.trim() : "";

  if (!bootId) {
    return Response.json({ ok: false, error: "missing_boot_id" }, { status: 400, headers: corsHeaders });
  }
  if (seq === null || seq <= 0) {
    return Response.json({ ok: false, error: "invalid_seq" }, { status: 400, headers: corsHeaders });
  }
  if (!eventType) {
    return Response.json({ ok: false, error: "missing_event_type" }, { status: 400, headers: corsHeaders });
  }

  const rawDetails = (body.details && typeof body.details === "object" && !Array.isArray(body.details))
    ? body.details as Record<string, unknown>
    : {};

  if (JSON.stringify(rawDetails).length > 1024) {
    return Response.json({ ok: false, error: "details_exceeds_1kb" }, { status: 400, headers: corsHeaders });
  }

  const ageMs = (typeof body.age_ms === "number" && !isNaN(body.age_ms) && body.age_ms >= 0)
    ? Math.floor(body.age_ms)
    : 0;

  const supabase = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data, error } = await supabase.rpc("iot_process_device_event", {
    p_device_key: deviceKey,
    p_api_key: deviceSecret,
    p_boot_id: bootId,
    p_seq: seq,
    p_event_type: eventType,
    p_age_ms: ageMs,
    p_details: rawDetails,
  });

  if (error) {
    console.error("Device event error:", error);
    return Response.json({ ok: false, error: "database_error", message: error.message }, { status: 500, headers: corsHeaders });
  }

  const httpStatus = typeof data?.status === "number" ? data.status : 200;
  return Response.json(data, { status: httpStatus, headers: corsHeaders });
});
