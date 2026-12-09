// Cloudflare Worker: security proxy between the public website and the n8n API.
// The API key lives ONLY in the Worker secret CLINIC_API_KEY (never in this file or the website).
const ORIGIN = "https://YOUR_GITHUB_USERNAME.github.io";          // exact site origin, no trailing slash
const UP = "https://YOUR-NGROK-DOMAIN/webhook/clinic";            // n8n production webhook base
const ROUTES = new Set(["GET /doctors", "GET /availability", "POST /appointments",
  "POST /appointments/reschedule", "POST /appointments/cancel"]);

export default {
  async fetch(req, env) {
    const cors = { "Access-Control-Allow-Origin": ORIGIN, "Access-Control-Allow-Methods": "GET,POST,OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type", "Vary": "Origin" };
    const J = (code, status) => new Response(JSON.stringify({ success: false, data: null, error: { code } }),
      { status, headers: { ...cors, "Content-Type": "application/json" } });
    if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
    if (req.headers.get("Origin") !== ORIGIN) return J("FORBIDDEN", 403);
    const u = new URL(req.url);
    if (!ROUTES.has(req.method + " " + u.pathname)) return J("NOT_FOUND", 404);
    let body;
    if (req.method === "POST") {
      body = await req.text();
      if (body.length > 4000) return J("ERROR_VALIDATION", 413);
      try { JSON.parse(body); } catch { return J("ERROR_VALIDATION", 400); }
    }
    const r = await fetch(UP + u.pathname + u.search, { method: req.method, body,
      headers: { "Content-Type": "application/json", "X-Clinic-Key": env.CLINIC_API_KEY,
        "ngrok-skip-browser-warning": "1" } });
    return new Response(r.body, { status: r.status, headers: { ...cors, "Content-Type": "application/json" } });
  },
};
