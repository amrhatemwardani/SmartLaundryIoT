import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-device-key, x-device-secret",
  "Access-Control-Allow-Methods": "GET, OPTIONS",
  "Cache-Control": "no-store",
};

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  if (req.method !== "GET") {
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

  const supabase = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data, error } = await supabase.rpc("iot_poll_reservation", {
    p_device_key: deviceKey,
    p_api_key: deviceSecret,
  });

  if (error) {
    console.error("Device poll error:", error);
    return Response.json({ ok: false, error: "database_error", message: error.message }, { status: 500, headers: corsHeaders });
  }

  const httpStatus = typeof data?.status === "number" ? data.status : 200;
  return Response.json(data, { status: httpStatus, headers: corsHeaders });
});
