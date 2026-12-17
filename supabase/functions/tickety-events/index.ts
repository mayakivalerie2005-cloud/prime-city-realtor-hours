// Supabase Edge Function: Tickety HTTP Events receiver
// Configure secrets (never commit values):
//   TICKETY_HTTP_EVENTS_TOKEN
//   SUPABASE_URL (normally provided by Supabase)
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

  const eventType = typeof event.type === "string" ? event.type : "";
  const payload = event.payload && typeof event.payload === "object" && !Array.isArray(event.payload)
    ? event.payload as Record<string, unknown>
    : null;

  if (!eventType.startsWith("ticket.") || !payload) {
    return json(400, { error: "Expected a Tickety ticket event" });
  }

  const ticketId = typeof payload.ticketId === "string" ? payload.ticketId : null;
  const eventHash = await sha256(rawBody);
  const supabase = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { error } = await supabase.from("tickety_event_inbox").upsert({
    event_hash: eventHash,
    event_type: eventType,
    ticket_id: ticketId,
    payload,
    received_at: new Date().toISOString(),
    processing_status: "received",
  }, { onConflict: "event_hash", ignoreDuplicates: true });

  if (error) {
    console.error("Could not store Tickety event:", error.message);
    return json(500, { error: "Could not store event" });
  }

  // A claim confirms a matching property appointment using the original claimant's Discord ID.
  // Do not infer the claimant from ticket creator or closer fields.
  if (eventType === "ticket.claim") {
    const claimedBy = typeof payload.claimedBy === "string" ? payload.claimedBy : null;
    if (ticketId && claimedBy) {
      const { error: claimError } = await supabase.rpc("process_property_tickety_claim", {
        p_ticket_id: ticketId,
        p_claimed_by_discord_id: claimedBy,
      });
      if (claimError) {
        console.error("Could not link Tickety claim to property appointment:", claimError.message);
        return json(500, { error: "Event stored, but appointment claim processing failed" });
      }
    }
  }

  return json(200, { success: true });
});
