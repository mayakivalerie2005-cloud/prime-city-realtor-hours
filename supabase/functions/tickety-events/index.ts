// Supabase Edge Function: Tickety HTTP Events receiver
// Configure secrets (never commit values):
//   TICKETY_HTTP_EVENTS_TOKEN
//   SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY
import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const json = (status: number, body: Record<string, unknown>) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

const sha256 = async (value: string) => {
  const bytes = new TextEncoder().encode(value);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
};

const asRecord = (value: unknown): Record<string, unknown> | null =>
  value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;

const asString = (value: unknown): string | null =>
  typeof value === "string" && value.trim() ? value.trim() : null;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json(405, { error: "Method not allowed" });

  const expectedToken = Deno.env.get("TICKETY_HTTP_EVENTS_TOKEN");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!expectedToken || !supabaseUrl || !serviceRoleKey) {
    console.error("Tickety receiver is missing required server secrets.");
    return json(503, { error: "Webhook receiver is not configured" });
  }

  const suppliedToken = req.headers.get("Authorization") ?? "";
  if (suppliedToken !== expectedToken && suppliedToken !== `Bearer ${expectedToken}`) {
    return json(401, { error: "Unauthorized" });
  }

  const rawBody = await req.text();
  if (rawBody.length > 256_000) return json(413, { error: "Payload too large" });

  let event: Record<string, unknown>;
  try {
    event = JSON.parse(rawBody);
  } catch {
    return json(400, { error: "Invalid JSON" });
  }

  const eventType = asString(event.type) ?? "";
  const payload = asRecord(event.payload);
  if (!eventType.startsWith("ticket.") || !payload) {
    return json(400, { error: "Expected a Tickety ticket event" });
  }

  // Tickety supplies two different identifiers:
  // payload.ticketId is its internal ticket reference;
  // payload.channel.id is the Discord channel ID stored by PRIME CITY appointments.
  const ticketyTicketId = asString(payload.ticketId);
  const channel = asRecord(payload.channel);
  const discordChannelId = asString(channel?.id);
  const eventHash = await sha256(rawBody);

  const supabase = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { error: storeError } = await supabase.from("tickety_event_inbox").upsert({
    event_hash: eventHash,
    event_type: eventType,
    ticket_id: ticketyTicketId,
    payload,
    received_at: new Date().toISOString(),
    processing_status: "received",
    processing_error: null,
    processed_at: null,
  }, { onConflict: "event_hash", ignoreDuplicates: true });

  if (storeError) {
    console.error("Could not store Tickety event:", storeError.message);
    return json(500, { error: "Could not store event" });
  }

  if (eventType !== "ticket.claim") {
    await supabase.from("tickety_event_inbox")
      .update({ processing_status: "ignored", processing_error: "Event type does not require appointment claim processing.", processed_at: new Date().toISOString() })
      .eq("event_hash", eventHash);
    return json(200, { success: true, ignored: true });
  }

  const claimedBy = asString(payload.claimedBy);
  if (!discordChannelId || !claimedBy) {
    const reason = !discordChannelId
      ? "Claim event did not contain payload.channel.id."
      : "Claim event did not contain payload.claimedBy.";
    await supabase.from("tickety_event_inbox")
      .update({ processing_status: "ignored", processing_error: reason, processed_at: new Date().toISOString() })
      .eq("event_hash", eventHash);
    console.warn(reason, { ticketyTicketId });
    return json(200, { success: true, appointmentLinked: false, reason });
  }

  // Match the appointment by its Discord channel ID and the claimant by their Discord user ID.
  const { data: linkedCount, error: claimError } = await supabase.rpc("process_property_tickety_claim", {
    p_ticket_id: discordChannelId,
    p_claimed_by_discord_id: claimedBy,
  });

  if (claimError) {
    console.error("Could not link Tickety claim to property appointment:", claimError.message);
    await supabase.from("tickety_event_inbox")
      .update({ processing_status: "failed", processing_error: claimError.message, processed_at: new Date().toISOString() })
      .eq("event_hash", eventHash);
    return json(500, { error: "Event stored, but appointment claim processing failed" });
  }

  const linked = Number(linkedCount ?? 0) > 0;
  const processingError = linked
    ? null
    : "No appointment was updated. Check that the Discord channel ID matches discord_ticket_id and claimedBy belongs to an active linked agent.";

  await supabase.from("tickety_event_inbox")
    .update({
      processing_status: linked ? "processed" : "ignored",
      processing_error: processingError,
      processed_at: new Date().toISOString(),
    })
    .eq("event_hash", eventHash);

  return json(200, {
    success: true,
    appointmentLinked: linked,
    discordChannelId,
    claimedBy,
    ticketyTicketId,
  });
});
