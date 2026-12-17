-- PRIME CITY: Discord identity link for existing payroll agent records.
-- Additive only. Does not change existing RLS policies or payroll calculations.
-- Apply only after reviewing against the live schema and testing in staging.

alter table public.agents
  add column if not exists discord_user_id text,
  add column if not exists discord_linked_at timestamptz,
  add column if not exists discord_link_method text;

alter table public.agents
  drop constraint if exists agents_discord_user_id_format_check;

alter table public.agents
  add constraint agents_discord_user_id_format_check
  check (
    discord_user_id is null
    or discord_user_id ~ '^[0-9]{17,20}$'
  );

alter table public.agents
  drop constraint if exists agents_discord_link_method_check;

alter table public.agents
  add constraint agents_discord_link_method_check
  check (
    discord_link_method is null
    or discord_link_method in ('management','oauth')
  );

-- A Discord account can only be linked to one PRIME CITY agent.
create unique index if not exists agents_discord_user_id_unique
  on public.agents(discord_user_id)
  where discord_user_id is not null;

-- Existing agents retain NULL values until management links them or they
-- complete the verified Discord OAuth flow. Existing RLS policies remain
-- unchanged: admins manage agent rows; agents can only read their own row.
