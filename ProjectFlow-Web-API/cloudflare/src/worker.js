// Cloudflare Worker for ProjectFlow:
// 1. Serves static PWA assets with security headers.
// 2. Runs daily cron (00:30 UTC / 07:30 WIB) to keep Supabase alive,
//    audit capacity/RLS/uptime, and trigger Push + Email health reports.

const MONITOR_SITE_URL = "https://projectflow.aptek.workers.dev";
const SUPABASE_API_URL = "https://rbdqwkokjryjkkdnzodi.supabase.co/functions/v1/projectflow-api";

const SECURITY_HEADERS = {
  "X-Content-Type-Options": "nosniff",
  "X-Frame-Options": "SAMEORIGIN",
  "Referrer-Policy": "strict-origin-when-cross-origin",
  "Permissions-Policy": "geolocation=(), microphone=()",
};

export default {
  async fetch(request, env) {
    const response = await env.ASSETS.fetch(request);
    const headers = new Headers(response.headers);
    for (const [key, value] of Object.entries(SECURITY_HEADERS)) {
      if (!headers.has(key)) headers.set(key, value);
    }
    return new Response(response.body, {
      status: response.status,
      statusText: response.statusText,
      headers,
    });
  },

  async scheduled(controller, env, ctx) {
    const run = async () => {
      // Omit `cloudflare` payload so Supabase Edge Function performs a real
      // external HTTPS + security-header probe from outside this Worker,
      // avoiding Cloudflare Worker self-fetch false alarms on workers.dev.
      const apiRes = await fetch(SUPABASE_API_URL, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "x-cron-secret": String(env.HEALTH_CRON_SECRET || ""),
        },
        body: JSON.stringify({
          method: "cronSystemHealthCheck",
        }),
      });
      const text = await apiRes.text().catch(() => "");
      console.log(JSON.stringify({
        event: "projectflow_cron_health",
        scheduledTime: controller.scheduledTime,
        apiStatus: apiRes.status,
        resultPreview: text.slice(0, 300),
      }));
    };

    ctx.waitUntil(run());
  },
};
