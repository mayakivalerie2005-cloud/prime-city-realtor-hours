-- PRIME CITY: cross-portal staff group chat, private messages and management-approved agent applications.
begin;

-- Allow an administrator to also have a linked agent record without changing admin privileges.
alter table public.profiles add column if not exists login_email text;
update public.profiles p set login_email=u.email from auth.users u where u.id=p.user_id and p.login_email is null;
alter table public.profiles drop constraint if exists profiles_check;
alter table public.profiles drop constraint if exists profiles_role_agent_id_check;
alter table public.profiles
  add constraint profiles_role_agent_id_check
  check ((role = 'admin') or (role = 'agent' and agent_id is not null));

-- Head of Real Estate is a valid payroll rank. Head inherits the senior daily limit in the UI.
alter table public.agents add column if not exists rank text;
alter table public.agents drop constraint if exists agents_rank_check;
alter table public.agents add constraint agents_rank_check
  check (rank is null or rank in (
    'Junior Estate Agent','Estate Agent','Senior Estate Agent','Head of Real Estate'
  ));

-- Linked admins must be able to use their own agent-scoped sales and payroll rows.
create or replace function public.current_agent_id()
returns uuid language sql stable security definer set search_path = public
as $$ select agent_id from public.profiles where user_id = auth.uid() $$;

-- Agent self-signup: auth user exists immediately, but no staff profile is granted until approval.
create table if not exists public.agent_applications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null unique references auth.users(id) on delete cascade,
  full_name text not null check (length(trim(full_name)) between 1 and 100),
  contact text not null check (length(trim(contact)) between 1 and 120),
  email text not null,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  reviewed_by uuid references auth.users(id),
  reviewed_at timestamptz,
  review_note text,
  created_at timestamptz not null default now()
);
create index if not exists agent_applications_status_created_idx
  on public.agent_applications(status, created_at desc);
alter table public.agent_applications enable row level security;
grant select, insert on public.agent_applications to authenticated;
drop policy if exists "Applicants submit own application" on public.agent_applications;
create policy "Applicants submit own application"
  on public.agent_applications for insert to authenticated
  with check (
    user_id = auth.uid()
    and status = 'pending'
    and lower(email) = lower(coalesce(auth.jwt()->>'email',''))
    and reviewed_by is null
    and reviewed_at is null
  );
drop policy if exists "Applicants read own application" on public.agent_applications;
create policy "Applicants read own application"
  on public.agent_applications for select to authenticated
  using (user_id = auth.uid() or public.current_user_role() = 'admin');
drop policy if exists "Admins manage applications" on public.agent_applications;
create policy "Admins manage applications"
  on public.agent_applications for update to authenticated
  using (public.current_user_role() = 'admin')
  with check (public.current_user_role() = 'admin');

create or replace function public.admin_review_agent_application(
  p_application_id uuid,
  p_approve boolean,
  p_rank text default 'Junior Estate Agent',
  p_review_note text default null
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_app public.agent_applications%rowtype;
  v_agent_id uuid;
begin
  if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators can review agent applications.';
  end if;
  select * into v_app from public.agent_applications
    where id = p_application_id for update;
  if not found or v_app.status <> 'pending' then
    raise exception 'This application is no longer pending.';
  end if;

  if p_approve then
    if p_rank is null or p_rank not in ('Junior Estate Agent','Estate Agent','Senior Estate Agent','Head of Real Estate') then
      raise exception 'Choose a valid staff rank.';
    end if;
    if exists(select 1 from public.profiles where user_id = v_app.user_id) then
      raise exception 'This account already has a staff profile.';
    end if;
    insert into public.agents(name,contact,rank,active)
      values(v_app.full_name,v_app.contact,p_rank,true)
      returning id into v_agent_id;
    insert into public.profiles(user_id,role,agent_id,staff_role,login_email)
      values(v_app.user_id,'agent',v_agent_id,p_rank,v_app.email);
    update public.agent_applications
      set status='approved', reviewed_by=auth.uid(), reviewed_at=now(),
          review_note=nullif(trim(coalesce(p_review_note,'')),'')
      where id=p_application_id;
    return jsonb_build_object('success',true,'status','approved','agent_id',v_agent_id);
  else
    update public.agent_applications
      set status='rejected', reviewed_by=auth.uid(), reviewed_at=now(),
          review_note=nullif(trim(coalesce(p_review_note,'')),'')
      where id=p_application_id;
    return jsonb_build_object('success',true,'status','rejected');
  end if;
end;
$$;
revoke all on function public.admin_review_agent_application(uuid,boolean,text,text) from public;
grant execute on function public.admin_review_agent_application(uuid,boolean,text,text) to authenticated;

-- Shared group chat uses conversation_id NULL. Private messages use a two-member conversation.
create table if not exists public.staff_chat_conversations (
  id uuid primary key default gen_random_uuid(),
  created_by uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
create table if not exists public.staff_chat_members (
  conversation_id uuid not null references public.staff_chat_conversations(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key(conversation_id,user_id)
);
create table if not exists public.staff_chat_messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid references public.staff_chat_conversations(id) on delete cascade,
  sender_user_id uuid not null references auth.users(id) on delete cascade,
  message text not null check (length(trim(message)) between 1 and 2000),
  created_at timestamptz not null default now()
);
create index if not exists staff_chat_messages_group_idx
  on public.staff_chat_messages(created_at desc) where conversation_id is null;
create index if not exists staff_chat_messages_dm_idx
  on public.staff_chat_messages(conversation_id,created_at desc);
alter table public.staff_chat_conversations enable row level security;
alter table public.staff_chat_members enable row level security;
alter table public.staff_chat_messages enable row level security;
grant select, insert on public.staff_chat_conversations to authenticated;
grant select, insert on public.staff_chat_members to authenticated;
grant select, insert on public.staff_chat_messages to authenticated;

drop policy if exists "Approved staff read conversations" on public.staff_chat_conversations;
create policy "Approved staff read conversations" on public.staff_chat_conversations
  for select to authenticated
  using (public.current_user_role() in ('admin','agent') and exists(
    select 1 from public.staff_chat_members m
    where m.conversation_id=id and m.user_id=auth.uid()
  ));
drop policy if exists "Approved staff create conversations" on public.staff_chat_conversations;
create policy "Approved staff create conversations" on public.staff_chat_conversations
  for insert to authenticated
  with check (public.current_user_role() in ('admin','agent') and created_by=auth.uid());
drop policy if exists "Members read chat membership" on public.staff_chat_members;
create policy "Members read chat membership" on public.staff_chat_members
  for select to authenticated
  using (user_id=auth.uid() or public.current_user_role()='admin');
drop policy if exists "Staff add self to chat" on public.staff_chat_members;
create policy "Staff add self to chat" on public.staff_chat_members
  for insert to authenticated
  with check (
    user_id=auth.uid()
    and public.current_user_role() in ('admin','agent')
    and exists(select 1 from public.staff_chat_conversations c
      where c.id=conversation_id and c.created_by=auth.uid())
  );
drop policy if exists "Approved staff read chat messages" on public.staff_chat_messages;
create policy "Approved staff read chat messages" on public.staff_chat_messages
  for select to authenticated
  using (
    public.current_user_role() in ('admin','agent')
    and (
      conversation_id is null
      or exists(select 1 from public.staff_chat_members m
        where m.conversation_id=staff_chat_messages.conversation_id
          and m.user_id=auth.uid())
    )
  );
drop policy if exists "Approved staff send chat messages" on public.staff_chat_messages;
create policy "Approved staff send chat messages" on public.staff_chat_messages
  for insert to authenticated
  with check (
    sender_user_id=auth.uid()
    and public.current_user_role() in ('admin','agent')
    and (
      conversation_id is null
      or exists(select 1 from public.staff_chat_members m
        where m.conversation_id=staff_chat_messages.conversation_id
          and m.user_id=auth.uid())
    )
  );

create or replace function public.create_staff_direct_conversation(p_other_user_id uuid)
returns uuid language plpgsql security definer set search_path=public
as $$
declare v_conversation_id uuid;
begin
  if auth.uid() is null or coalesce(public.current_user_role(),'') not in ('admin','agent') then
    raise exception 'Approved staff sign-in required.';
  end if;
  if p_other_user_id is null or p_other_user_id=auth.uid()
     or not exists(select 1 from public.profiles where user_id=p_other_user_id) then
    raise exception 'Choose another approved staff member.';
  end if;
  select c.id into v_conversation_id
  from public.staff_chat_conversations c
  join public.staff_chat_members a on a.conversation_id=c.id and a.user_id=auth.uid()
  join public.staff_chat_members b on b.conversation_id=c.id and b.user_id=p_other_user_id
  where (select count(*) from public.staff_chat_members x where x.conversation_id=c.id)=2
  limit 1;
  if v_conversation_id is not null then return v_conversation_id; end if;
  insert into public.staff_chat_conversations(created_by) values(auth.uid())
    returning id into v_conversation_id;
  insert into public.staff_chat_members(conversation_id,user_id)
    values(v_conversation_id,auth.uid()),(v_conversation_id,p_other_user_id);
  return v_conversation_id;
end;
$$;
revoke all on function public.create_staff_direct_conversation(uuid) from public;
grant execute on function public.create_staff_direct_conversation(uuid) to authenticated;

-- Realtime delivery for both portals (safe if the publication/table already exists).
do $$
begin
  if exists(select 1 from pg_publication where pubname='supabase_realtime')
     and not exists(select 1 from pg_publication_tables
       where pubname='supabase_realtime' and schemaname='public'
         and tablename='staff_chat_messages') then
    alter publication supabase_realtime add table public.staff_chat_messages;
  end if;
end $$;

commit;
