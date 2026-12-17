-- PRIME CITY: Discord management audit history
-- Run this migration in Supabase SQL Editor before deploying the updated payroll page.

create table if not exists public.discord_link_audit (
  id uuid primary key default gen_random_uuid(),
  agent_id uuid not null references public.agents(id) on delete restrict,
  agent_name text not null,
  action text not null check (action in ('add','change','unlink')),
  old_discord_user_id text,
  new_discord_user_id text,
  actor_user_id uuid not null references auth.users(id) on delete restrict,
  created_at timestamptz not null default now()
);

create index if not exists discord_link_audit_created_at_idx
  on public.discord_link_audit(created_at desc);
create index if not exists discord_link_audit_agent_id_idx
  on public.discord_link_audit(agent_id);

alter table public.discord_link_audit enable row level security;

drop policy if exists "Admins read Discord link audit" on public.discord_link_audit;
create policy "Admins read Discord link audit"
  on public.discord_link_audit
  for select
  to authenticated
  using (public.current_user_role() = 'admin');

create or replace function public.manage_agent_discord_link(
  p_agent_id uuid,
  p_discord_user_id text,
  p_action text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_actor uuid := auth.uid();
  v_agent public.agents%rowtype;
  v_old_id text;
  v_new_id text;
  v_action text := lower(trim(p_action));
begin
  if v_actor is null then
    return jsonb_build_object('success', false, 'error', 'You must be signed in.');
  end if;

  if not exists (
    select 1 from public.profiles
    where user_id = v_actor and role = 'admin'
  ) then
    return jsonb_build_object('success', false, 'error', 'Administrator access is required.');
  end if;

  if v_action not in ('add','change','unlink') then
    return jsonb_build_object('success', false, 'error', 'Invalid Discord link action.');
  end if;

  if v_action = 'unlink' then
    if p_discord_user_id is not null then
      return jsonb_build_object('success', false, 'error', 'Unlink must not include a Discord ID.');
    end if;
  elsif p_discord_user_id is null or p_discord_user_id !~ '^[0-9]{17,20}$' then
    return jsonb_build_object('success', false, 'error', 'Enter a valid Discord user ID.');
  end if;

  select * into v_agent
  from public.agents
  where id = p_agent_id
  for update;

  if not found then
    return jsonb_build_object('success', false, 'error', 'Agent not found.');
  end if;

  v_old_id := v_agent.discord_user_id;
  v_new_id := case when v_action = 'unlink' then null else p_discord_user_id end;

  if v_action = 'add' and v_old_id is not null then
    return jsonb_build_object('success', false, 'error', 'This agent already has a Discord ID. Use Change ID instead.');
  end if;

  if v_action = 'change' and v_old_id is null then
    return jsonb_build_object('success', false, 'error', 'This agent has no Discord ID. Use Add ID instead.');
  end if;

  if v_action = 'unlink' and v_old_id is null then
    return jsonb_build_object('success', false, 'error', 'This agent is not linked to Discord.');
  end if;

  if v_new_id is not null and exists (
    select 1 from public.agents
    where discord_user_id = v_new_id and id <> p_agent_id
  ) then
    return jsonb_build_object('success', false, 'error', 'This Discord account is already linked to another agent.');
  end if;

  update public.agents
  set discord_user_id = v_new_id,
      discord_linked_at = case when v_new_id is null then null else now() end,
      discord_link_method = case when v_new_id is null then null else 'management' end
  where id = p_agent_id;

  insert into public.discord_link_audit (
    agent_id, agent_name, action, old_discord_user_id,
    new_discord_user_id, actor_user_id
  ) values (
    v_agent.id, v_agent.name, v_action, v_old_id,
    v_new_id, v_actor
  );

  return jsonb_build_object('success', true);
exception
  when unique_violation then
    return jsonb_build_object('success', false, 'error', 'This Discord account is already linked to another agent.');
end;
$$;

revoke all on function public.manage_agent_discord_link(uuid,text,text) from public;
grant execute on function public.manage_agent_discord_link(uuid,text,text) to authenticated;
