// Post the PRIME CITY Property & Tax Portal staff announcement through the existing bot.
// Required Edge Function secrets: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, DISCORD_BOT_TOKEN.
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const CHANNEL_ID = "1583197874538287154";
const PORTAL_URL = "https://mayakivalerie2005-cloud.github.io/prime-city-realtor-hours/prime-city-property-tax/";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return Response.json({ error: "POST required" }, { status: 405, headers: cors });

  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const botToken = Deno.env.get("DISCORD_BOT_TOKEN");
  const authorization = req.headers.get("Authorization") || "";
  const jwt = authorization.replace(/^Bearer\\s+/i, "");
  if (!url || !serviceKey || !botToken || !jwt) {
    return Response.json({ error: "Server configuration or staff session is missing." }, { status: 503, headers: cors });
  }

  const db = createClient(url, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: `Bearer ${jwt}` } },
  });
  const { data: userData, error: userError } = await db.auth.getUser(jwt);
  if (userError || !userData.user) {
    return Response.json({ error: "Please sign in to the PRIME CITY staff portal first." }, { status: 401, headers: cors });
  }

  const { data: role, error: roleError } = await db.rpc("current_user_role");
  if (roleError || !["admin", "agent"].includes(role)) {
    return Response.json({ error: "PRIME CITY staff access is required." }, { status: 403, headers: cors });
  }

  const embed = {
    title: "🏙️ PRIME CITY REAL ESTATE | PROPERTY & TAX PORTAL",
    description: "The Property & Tax Portal is the central workspace for staff to manage property records, homeowner information and weekly property tax activity.",
    color: 0xD98BA8,
    fields: [
      {
        name: "What staff can access",
        value: "• Property registrations and ownership records\n• Homeowner profiles and linked properties\n• Weekly tax balances, due dates and payment history\n• Payment submissions and approval status\n• Appointments, inspections and documents\n• Tax disputes, management reviews and waivers",
        inline: false,
      },
      {
        name: "Property tax rate",
        value: "**3% of the property's original purchase price per week** across Districts 1–6.",
        inline: false,
      },
      {
        name: "Staff reminders",
        value: "• Keep property and homeowner records accurate.\n• Submit payments and property changes through the portal for review.\n• Official submissions remain pending until approved by authorised management.\n• Tax-linked appointment requests must be made at least 2 days before the due date.",
        inline: false,
      },
    ],
    url: PORTAL_URL,
    footer: { text: "PRIME CITY R|E • Staff access • All dates and schedules use WAT" },
  };

  const response = await fetch(`https://discord.com/api/v10/channels/${CHANNEL_ID}/messages`, {
    method: "POST",
    headers: { Authorization: `Bot ${botToken}`, "Content-Type": "application/json" },
    body: JSON.stringify({ embeds: [embed], allowed_mentions: { parse: [] } }),
  });

  if (!response.ok) {
    const detail = (await response.text()).slice(0, 1200);
    return Response.json({ error: "Discord could not post the staff announcement.", detail }, { status: 502, headers: cors });
  }

  const message = await response.json();
  return Response.json({
    success: true,
    channel_id: CHANNEL_ID,
    message_id: message.id,
    message_url: `https://discord.com/channels/${message.guild_id}/${CHANNEL_ID}/${message.id}`,
  }, { headers: cors });
});
