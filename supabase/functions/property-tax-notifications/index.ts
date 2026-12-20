// PRIME CITY Property & Tax Discord DM dispatcher.
// Deploy as a Supabase Edge Function named property-tax-notifications.
// Required Supabase secrets: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, DISCORD_BOT_TOKEN.

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405, headers: cors });

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const botToken = Deno.env.get("DISCORD_BOT_TOKEN");
  if (!supabaseUrl || !serviceKey || !botToken) {
    return Response.json({ error: "Missing server-side environment configuration." }, { status: 500, headers: cors });
  }

  const headers = {
    apikey: serviceKey,
    Authorization: `Bearer ${serviceKey}`,
    "Content-Type": "application/json",
  };
  const base = supabaseUrl.replace(/\/$/, "");
  const rpc = await fetch(`${base}/rest/v1/rpc/enqueue_property_tax_reminders`, {
    method: "POST", headers, body: "{}",
  });
  if (!rpc.ok) {
    const detail = await rpc.text();
    return Response.json({ error: "Could not enqueue tax reminders.", detail }, { status: 502, headers: cors });
  }

  const appointmentRpc = await fetch(`${base}/rest/v1/rpc/enqueue_property_appointment_reminders`, {
    method: "POST", headers, body: "{}",
  });
  if (!appointmentRpc.ok) {
    const detail = await appointmentRpc.text();
    return Response.json({ error: "Could not enqueue appointment reminders.", detail }, { status: 502, headers: cors });
  }

  const pendingRes = await fetch(
    `${base}/rest/v1/property_discord_notifications?status=in.(pending,failed)&attempts=lt.5&select=id,recipient_discord_id,message_content,attempts&order=created_at.asc&limit=100`,
    { headers },
  );
  if (!pendingRes.ok) {
    return Response.json({ error: "Could not load pending notifications.", detail: await pendingRes.text() }, { status: 502, headers: cors });
  }

  const pending = await pendingRes.json();
  let sent = 0;
  let failed = 0;

  for (const item of pending) {
    let failure = "";
    const attemptNumber = item.attempts + 1;
    const processingPatch = await fetch(`${base}/rest/v1/property_discord_notifications?id=eq.${item.id}`, {
      method: "PATCH", headers: { ...headers, Prefer: "return=minimal" },
      body: JSON.stringify({ status: "processing", attempts: attemptNumber, last_error: null }),
    });
    if (!processingPatch.ok) {
      failed++;
      continue;
    }
    try {
      const dmRes = await fetch("https://discord.com/api/v10/users/@me/channels", {
        method: "POST",
        headers: { Authorization: `Bot ${botToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ recipient_id: item.recipient_discord_id }),
      });
      if (!dmRes.ok) throw new Error(`Discord DM channel error ${dmRes.status}: ${await dmRes.text()}`);
      const dm = await dmRes.json();

      const messageRes = await fetch(`https://discord.com/api/v10/channels/${dm.id}/messages`, {
        method: "POST",
        headers: { Authorization: `Bot ${botToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ content: item.message_content, allowed_mentions: { parse: [] } }),
      });
      if (!messageRes.ok) throw new Error(`Discord message error ${messageRes.status}: ${await messageRes.text()}`);

      const patch = await fetch(`${base}/rest/v1/property_discord_notifications?id=eq.${item.id}`, {
        method: "PATCH", headers: { ...headers, Prefer: "return=minimal" },
        body: JSON.stringify({ status: "sent", sent_at: new Date().toISOString(), last_error: null }),
      });
      if (!patch.ok) throw new Error(`Could not mark notification sent: ${await patch.text()}`);
      sent++;
    } catch (err) {
      failure = String(err instanceof Error ? err.message : err).slice(0, 1800);
      await fetch(`${base}/rest/v1/property_discord_notifications?id=eq.${item.id}`, {
        method: "PATCH", headers: { ...headers, Prefer: "return=minimal" },
        body: JSON.stringify({ status: "failed", last_error: failure }),
      });
      failed++;
    }
  }

  return Response.json({ queued_by_daily_scan: true, processed: pending.length, sent, failed }, { headers: cors });
});
