// Shared IoT auth and response utilities for Supabase Edge Functions

export const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-device-key, x-device-secret",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Cache-Control": "no-store",
};

export function jsonResponse(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json",
    },
  });
}

export function extractDeviceCredentials(req: Request): { deviceKey: string; deviceSecret: string } {
  const deviceKey = req.headers.get("x-device-key")?.trim() || "";
  const deviceSecret = req.headers.get("x-device-secret")?.trim() || "";
  return { deviceKey, deviceSecret };
}
