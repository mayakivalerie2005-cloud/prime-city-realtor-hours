import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function respond(status: number, body: Record<string, unknown>) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return respond(405, { error: "Method not allowed" });

  try {
    const authHeader = req.headers.get("Authorization");
    if (!authHeader?.startsWith("Bearer ")) {
      return respond(401, { error: "A signed-in payroll session is required." });
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL");
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? Deno.env.get("SERVICE_ROLE_KEY");
    if (!supabaseUrl || !anonKey || !serviceKey) {
      console.error("Missing required Supabase environment configuration.");
      return respond(503, { error: "Server configuration incomplete." });
    }

    // Validate the caller using their own Supabase access token.
    const callerClient = createClient(supabaseUrl, anonKey, {
      global: { headers: { Authorization: authHeader } },
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: userData, error: userError } = await callerClient.auth.getUser();
    if (userError || !userData.user) {
      return respond(401, { error: "Your payroll session could not be verified." });
    }

    const user = userData.user;
    let discordIdentity = (user.identities ?? []).find(
      (identity) => identity.provider === "discord",
    );

    // Use service-role access only after verifying the caller. The user ID
    // comes exclusively from the access token verified above.
    const adminClient = createClient(supabaseUrl, serviceKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });

    // Some Auth responses omit identities. Check the Admin API before
    // deciding that the Discord identity is missing.
    if (!discordIdentity) {
      const { data: adminUserData, error: adminUserError } =
        await adminClient.auth.admin.getUserById(user.id);
      if (adminUserError) {
        console.error("Auth identity lookup failed:", adminUserError.message);
        return respond(500, { error: "Could not verify your Discord identity." });
      }
      discordIdentity = (adminUserData.user?.identities ?? []).find(
        (identity) => identity.provider === "discord",
      );
    }

    // Supabase JS AuthIdentity objects expose the provider account ID inside
    // identity_data. The database column provider_id is not a top-level
    // property on the AuthIdentity object.
    const discordUserId = String(
      discordIdentity?.identity_data?.provider_id ??
      discordIdentity?.identity_data?.sub ??
      "",
    );

    if (!discordUserId) {
      console.error("Discord identity was returned without provider_id/sub in identity_data.", {
        authUserId: user.id,
        identityProviders: (user.identities ?? []).map((identity) => identity.provider),
      });
      return respond(409, {
        error: "Your Discord identity was found, but Supabase did not return its Discord account ID. Please contact management.",
      });
    }
    if (!/^[0-9]{17,20}$/.test(discordUserId)) {
      console.error("Discord identity returned an unexpected provider ID format.");
      return respond(422, { error: "Discord returned an invalid account identifier." });
    }

    const { data: profile, error: profileError } = await adminClient
      .from("profiles")
      .select("role, agent_id")
      .eq("user_id", user.id)
      .maybeSingle();

    if (profileError) {
      console.error("Profile lookup failed:", profileError.message);
      return respond(500, { error: "Could not verify your staff profile." });
    }
    if (!profile || !["agent", "admin"].includes(profile.role) || !profile.agent_id) {
      return respond(403, { error: "Your signed-in account must be linked to an active PRIME CITY agent record before Discord can be connected." });
    }

    const { data: agent, error: agentError } = await adminClient
      .from("agents")
      .select("id, active, deleted_at, discord_user_id")
      .eq("id", profile.agent_id)
      .maybeSingle();

    if (agentError || !agent || !agent.active || agent.deleted_at) {
      return respond(403, { error: "Your agent record is inactive or unavailable. Contact management." });
    }

    const { data: existing, error: existingError } = await adminClient
      .from("agents")
      .select("id")
      .eq("discord_user_id", discordUserId)
      .neq("id", agent.id)
      .maybeSingle();

    if (existingError) {
      console.error("Discord duplicate lookup failed:", existingError.message);
      return respond(500, { error: "Could not check whether this Discord account is already linked." });
    }
    if (existing) {
      return respond(409, { error: "This Discord account is already linked to another PRIME CITY agent." });
    }

    // Agents may establish their first link, but only management can replace it.
    if (agent.discord_user_id && agent.discord_user_id !== discordUserId) {
      return respond(409, {
        error: "Your agent account already has a different Discord account linked. Contact management to change it.",
      });
    }

    const { error: updateError } = await adminClient
      .from("agents")
      .update({
        discord_user_id: discordUserId,
        discord_linked_at: new Date().toISOString(),
        discord_link_method: "oauth",
      })
      .eq("id", agent.id);

    if (updateError) {
      console.error("Discord link update failed:", updateError.message, updateError.code);
      if (updateError.code === "23505") {
        return respond(409, { error: "This Discord account is already linked to another agent." });
      }
      return respond(500, { error: "Could not save your Discord link." });
    }

    return respond(200, {
      success: true,
      message: "Your Discord account is linked to your PRIME CITY agent profile.",
    });
  } catch (error) {
    console.error("Unexpected Discord linking error:", error);
    return respond(500, { error: "Unexpected server error." });
  }
});
