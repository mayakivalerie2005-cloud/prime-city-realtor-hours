// Admin-only manual tax notification endpoint. Bot credentials remain server-side.
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-supabase-api-version, x-requested-with",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Max-Age": "86400",
  "Vary": "Origin",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json" },
  });
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  const url = Deno.env.get("SUPABASE_URL")?.replace(/\/$/, "");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const auth = req.headers.get("Authorization") || "";
  if (!url || !serviceKey || !anonKey || !auth.startsWith("Bearer ")) {
    return json({ error: "Missing server configuration or sign-in." }, 401);
  }
  const userRes = await fetch(url + "/auth/v1/user", { headers: { apikey: anonKey, Authorization: auth } });
  if (!userRes.ok) return json({ error: "Your session is invalid. Please sign in again." }, 401);
  const user = await userRes.json();
  const profileRes = await fetch(url + "/rest/v1/profiles?user_id=eq." + encodeURIComponent(user.id) + "&select=role&limit=1", {
    headers: { apikey: serviceKey, Authorization: "Bearer " + serviceKey },
  });
  const profiles = profileRes.ok ? await profileRes.json() : [];
  if (profiles[0]?.role !== "admin") return json({ error: "Administrator access is required." }, 403);

  let body;
  try { body = await req.json(); } catch { return json({ error: "Invalid request." }, 400); }
  const isPaymentConfirmation = body?.action === "payment_confirmation";
  if (isPaymentConfirmation && !body?.payment_id) {
    return json({ error: "An approved payment record is required." }, 400);
  }
  if (!isPaymentConfirmation && (!body?.obligation_id || !["two_day", "due_today", "overdue"].includes(body.kind))) {
    return json({ error: "A valid tax obligation and notification type are required." }, 400);
  }
  const rpcName = isPaymentConfirmation ? "admin_queue_payment_confirmation" : "admin_queue_property_tax_notification";
  const rpcArgs = isPaymentConfirmation
    ? { p_payment_id: body.payment_id }
    : { p_obligation_id: body.obligation_id, p_kind: body.kind };
  const queued = await fetch(url + "/rest/v1/rpc/" + rpcName, {
    method: "POST",
    headers: { apikey: anonKey, Authorization: auth, "Content-Type": "application/json" },
    body: JSON.stringify(rpcArgs),
  });
  if (!queued.ok) return json({ error: "Could not queue the notification.", detail: await queued.text() }, 400);
  const notificationId = await queued.json();

  const dispatch = await fetch(url + "/functions/v1/property-tax-notifications", {
    method: "POST",
    headers: { apikey: serviceKey, Authorization: "Bearer " + serviceKey, "Content-Type": "application/json" },
    body: "{}",
  });
  if (!dispatch.ok) return json({ queued: true, notification_id: notificationId, warning: "Notification queued but dispatcher failed: " + (await dispatch.text()).slice(0, 500) }, 202);
  const result = await dispatch.json();
  return json({ queued: true, notification_id: notificationId, dispatch: result });
});
