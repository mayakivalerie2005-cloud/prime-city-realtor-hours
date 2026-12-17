-- PRIME CITY: Preserve Discord audit history when an agent is permanently deleted.
-- Keep the agent name and event details, but detach the audit row from the deleted agent.

begin;

alter table public.discord_link_audit
  alter column agent_id drop not null;

alter table public.discord_link_audit
  drop constraint if exists discord_link_audit_agent_id_fkey;

alter table public.discord_link_audit
  add constraint discord_link_audit_agent_id_fkey
  foreign key (agent_id)
  references public.agents(id)
  on delete set null;

commit;
