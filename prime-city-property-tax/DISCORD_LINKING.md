# PRIME CITY Discord account linking

## Agreed behaviour

- Management can manually link, replace, or clear an agent's Discord User ID.
- An authenticated agent can link their own Discord account using Discord OAuth.
- Both methods write to the same `public.agents.discord_user_id` field.
- A Discord User ID may be linked to only one agent.
- Agent self-linking must never allow changing another agent's record or any payroll fields.
- Existing Supabase Auth accounts remain the only staff accounts. Do not create duplicate users.

## Database change

The additive migration `supabase/migrations/202612170002_agent_discord_linking.sql` adds:

- `agents.discord_user_id`
- `agents.discord_linked_at`
- `agents.discord_link_method` (`management` or `oauth`)
- A format check for numeric Discord snowflake IDs.
- A unique partial index so non-null Discord IDs cannot be duplicated.

The migration does not alter current RLS policies. Management writes continue through the existing admin policy. Agent self-linking must be performed by a server-side Edge Function after verifying the authenticated Supabase user and the linked Discord OAuth identity; do not grant agents general UPDATE access to `agents`.

## OAuth setup still required

1. Create/configure a Discord application and OAuth redirect URI.
2. Enable Discord as an OAuth provider in the existing Supabase project's Auth provider settings.
3. Configure provider credentials in Supabase Auth settings; never place a Discord client secret in browser code or Git.
4. Use Supabase Auth's identity-linking flow for the currently authenticated staff user, not a separate sign-in flow that replaces the staff session.
5. Add a server-side function that verifies the caller's Supabase JWT, reads that user's verified Discord identity, confirms the caller maps to exactly one active agent profile, and writes only that agent's Discord link using service-role access.
6. Handle duplicate Discord IDs and unlink/relink audit records safely.

## Tickety integration

- Tickety event payloads must be normalized only after real claim-event payloads have been captured.
- Match Tickety's Discord user ID to `agents.discord_user_id`.
- Do not infer the claimant from `creatorId` or `closerId`; those fields represent ticket creator and closer in the observed close payload.
- Unmatched IDs remain unassigned for management review.

## Deployment safety

This is development-branch documentation and migration only. Do not apply the migration or deploy linking code to production until OAuth provider configuration, Edge Function authorization, RLS behaviour, duplicate handling, and the end-to-end flow have been tested.
