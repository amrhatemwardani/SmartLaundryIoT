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
  const vibRmsG = typeof body.vib_rms_g === "number" && !isNaN(body.vib_rms_g) ? body.vib_rms_g : null;
  const machineState = typeof body.machine_state === "string" ? body.machine_state.trim() : "";

  if (!bootId) {
    return Response.json({ ok: false, error: "missing_boot_id" }, { status: 400, headers: corsHeaders });
  }
  if (seq === null || seq <= 0) {
    return Response.json({ ok: false, error: "invalid_seq" }, { status: 400, headers: corsHeaders });
  }
  if (vibRmsG === null) {
    return Response.json({ ok: false, error: "invalid_vib_rms_g" }, { status: 400, headers: corsHeaders });
  }
  if (!machineState) {
    return Response.json({ ok: false, error: "missing_machine_state" }, { status: 400, headers: corsHeaders });
  }

  const source = typeof body.source === "string" ? body.source : "esp32";
  const door = typeof body.door === "string" ? body.door : "closed";
  const uptimeMs = typeof body.uptime_ms === "number" ? Math.floor(body.uptime_ms) : null;
  const wifiRssi = typeof body.wifi_rssi === "number" ? Math.floor(body.wifi_rssi) : null;
  const mpuOk = typeof body.mpu_ok === "boolean" ? body.mpu_ok : true;

  const supabase = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data, error } = await supabase.rpc("iot_process_machine_state", {
    p_device_key: deviceKey,
    p_api_key: deviceSecret,
    p_boot_id: bootId,
    p_seq: seq,
    p_vib_rms_g: vibRmsG,
    p_machine_state: machineState,
    p_source: source,
    p_door: door,
    p_uptime_ms: uptimeMs,
    p_wifi_rssi: wifiRssi,
    p_mpu_ok: mpuOk,
  });

  if (error) {
    console.error("Machine state error:", error);
    return Response.json({ ok: false, error: "database_error", message: error.message }, { status: 500, headers: corsHeaders });
  }

  const httpStatus = typeof data?.status === "number" ? data.status : 200;
  return Response.json(data, { status: httpStatus, headers: corsHeaders });
});
