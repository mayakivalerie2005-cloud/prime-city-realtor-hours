// Admin-only manual tax notification endpoint. Bot credentials remain server-side.
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return Response.json({ error: "Method not allowed" }, { status: 405, headers: cors });
  const url = Deno.env.get("SUPABASE_URL")?.replace(/\/$/, "");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const auth = req.headers.get("Authorization") || "";
  if (!url || !serviceKey || !anonKey || !auth.startsWith("Bearer ")) {
    return Response.json({ error: "Missing server configuration or sign-in." }, { status: 401, headers: cors });
  }
  const userRes = await fetch(url + "/auth/v1/user", { headers: { apikey: anonKey, Authorization: auth } });
  if (!userRes.ok) return Response.json({ error: "Your session is invalid. Please sign in again." }, { status: 401, headers: cors });
  const user = await userRes.json();
  const profileRes = await fetch(url + "/rest/v1/profiles?user_id=eq." + encodeURIComponent(user.id) + "&select=role&limit=1", {
    headers: { apikey: serviceKey, Authorization: "Bearer " + serviceKey },
  });
  const profiles = profileRes.ok ? await profileRes.json() : [];
  if (profiles[0]?.role !== "admin") return Response.json({ error: "Administrator access is required." }, { status: 403, headers: cors });

  let body;
  try { body = await req.json(); } catch { return Response.json({ error: "Invalid request." }, { status: 400, headers: cors }); }
  if (!body?.obligation_id || !["two_day", "due_today", "overdue"].includes(body.kind)) {
    return Response.json({ error: "A valid tax obligation and notification type are required." }, { status: 400, headers: cors });
  }
  const queued = await fetch(url + "/rest/v1/rpc/admin_queue_property_tax_notification", {
    method: "POST",
    headers: { apikey: anonKey, Authorization: auth, "Content-Type": "application/json" },
    body: JSON.stringify({ p_obligation_id: body.obligation_id, p_kind: body.kind }),
  });
  if (!queued.ok) return Response.json({ error: "Could not queue the notification.", detail: await queued.text() }, { status: 400, headers: cors });
  const notificationId = await queued.json();

  const dispatch = await fetch(url + "/functions/v1/property-tax-notifications", {
    method: "POST",
    headers: { apikey: serviceKey, Authorization: "Bearer " + serviceKey, "Content-Type": "application/json" },
    body: "{}",
  });
  if (!dispatch.ok) return Response.json({ queued: true, notification_id: notificationId, warning: "Notification queued but dispatcher failed: " + (await dispatch.text()).slice(0, 500) }, { status: 202, headers: cors });
  const result = await dispatch.json();
  return Response.json({ queued: true, notification_id: notificationId, dispatch: result }, { headers: cors });
});
