// PRIME CITY homeowner Discord slash-command endpoint.
// Configure DISCORD_PUBLIC_KEY, SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY as Edge Function secrets.
// Register a /tax-balance command with no options and point the Discord Interactions Endpoint URL here.
const cors = { "Content-Type": "application/json" };

function hexToBytes(hex: string) {
  return new Uint8Array((hex.match(/.{1,2}/g) || []).map((b) => parseInt(b, 16)));
}

async function verifyDiscord(req: Request, body: string, publicKey: string) {
  const signature = req.headers.get("x-signature-ed25519") || "";
  const timestamp = req.headers.get("x-signature-timestamp") || "";
  if (!signature || !timestamp) return false;
  try {
    const key = await crypto.subtle.importKey("raw", hexToBytes(publicKey), { name: "Ed25519" }, false, ["verify"]);
    return await crypto.subtle.verify({ name: "Ed25519" }, key, hexToBytes(signature), new TextEncoder().encode(timestamp + body));
  } catch {
    return false;
  }
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });
  const publicKey = Deno.env.get("DISCORD_PUBLIC_KEY");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!publicKey || !supabaseUrl || !serviceKey) {
    return Response.json({ error: "Server configuration is incomplete." }, { status: 500 });
  }

  const body = await req.text();
  if (!await verifyDiscord(req, body, publicKey)) return new Response("Invalid request signature", { status: 401 });
  const interaction = JSON.parse(body);

  if (interaction.type === 1) return Response.json({ type: 1 });

  if (interaction.type === 2 && interaction.data?.name === "tax-balance") {
    const discordId = interaction.member?.user?.id || interaction.user?.id;
    if (!discordId) return Response.json({ type: 4, data: { content: "I could not identify your Discord account.", flags: 64 } });

    const base = supabaseUrl.replace(/\/$/, "");
    const headers = { apikey: serviceKey, Authorization: `Bearer ${serviceKey}`, "Content-Type": "application/json" };
    const propsRes = await fetch(`${base}/rest/v1/properties?owner_discord_id=eq.${encodeURIComponent(discordId)}&status=eq.active&select=id,property_ref,owner_ic_name`, { headers });
    if (!propsRes.ok) return Response.json({ type: 4, data: { content: "Tax records are temporarily unavailable. Please contact PRIME CITY Real Estate.", flags: 64 } });
    const props = await propsRes.json();
    if (!props.length) return Response.json({ type: 4, data: { content: "I could not find an active property linked to your Discord account. Please contact PRIME CITY Real Estate to link your account.", flags: 64 } });

    const ids = props.map((p: {id:string}) => p.id).join(",");
    const obligationsRes = await fetch(`${base}/rest/v1/property_tax_obligations?property_id=in.(${ids})&select=property_id,due_date,amount_due,status,id&order=due_date.asc`, { headers });
    if (!obligationsRes.ok) return Response.json({ type: 4, data: { content: "Tax records are temporarily unavailable. Please contact PRIME CITY Real Estate.", flags: 64 } });
    const obligations = await obligationsRes.json();
    const obligationIds = obligations.map((o: {id:string}) => o.id).join(",");
    const payRes = obligationIds ? await fetch(`${base}/rest/v1/property_tax_payments?obligation_id=in.(${obligationIds})&status=in.(approved,pending_approval)&select=obligation_id,amount_received,status`, { headers }) : null;
    const payments = payRes && payRes.ok ? await payRes.json() : [];
    const lines: string[] = [];
    for (const property of props) {
      const rows = obligations.filter((o: {property_id:string}) => o.property_id === property.id && !["paid","waived"].includes(o.status));
      const outstanding = rows.reduce((sum: number, o: {id:string,amount_due:number}) => {
        const committed = payments.filter((pay: {obligation_id:string}) => pay.obligation_id === o.id).reduce((n: number, pay: {amount_received:number}) => n + Number(pay.amount_received), 0);
        return sum + Math.max(0, Number(o.amount_due) - committed);
      }, 0);
      lines.push(`**${property.property_ref}** — Outstanding: ${outstanding.toLocaleString("en-US")}`);
      for (const o of rows) {
        const committed = payments.filter((pay: {obligation_id:string}) => pay.obligation_id === o.id).reduce((n: number, pay: {amount_received:number}) => n + Number(pay.amount_received), 0);
        lines.push(`  • Due ${o.due_date}: ${Math.max(0, Number(o.amount_due)-committed).toLocaleString("en-US")} (${o.status.replaceAll("_"," ")})`);
      }
    }
    const content = `**PRIME CITY · Your Property Tax Balance**\n${lines.join("\n")}\n\nFor payment arrangements or corrections, please open a property tax ticket with PRIME CITY Real Estate.`;
    return Response.json({ type: 4, data: { content: content.slice(0, 1900), flags: 64 } });
  }

  return Response.json({ type: 4, data: { content: "Unknown PRIME CITY command.", flags: 64 } });
});
