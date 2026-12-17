-- PRIME CITY Agent Performance, Activity & Promotion Reviews
begin;

create table if not exists public.agent_activities (
  id uuid primary key default gen_random_uuid(),
  agent_id uuid not null references public.agents(id) on delete cascade,
  activity_type text not null check (activity_type in ('client_enquiry','property_viewing','client_follow_up','appointment')),
  activity_date date not null default (now() at time zone 'Africa/Lagos')::date,
  quantity integer not null default 1 check (quantity between 1 and 100),
  notes text check (notes is null or length(notes) <= 1000),
  submitted_by uuid not null default auth.uid() references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists agent_activities_agent_date_idx
  on public.agent_activities(agent_id, activity_date desc);

create table if not exists public.agent_performance_reviews (
  id uuid primary key default gen_random_uuid(),
  agent_id uuid not null references public.agents(id) on delete cascade,
  review_date date not null default (now() at time zone 'Africa/Lagos')::date,
  strengths text,
  improvements text,
  management_notes text,
  promotion_recommendation text not null default 'not_yet'
    check (promotion_recommendation in ('not_yet','recommend','not_recommend')),
  outcome text not null default 'pending'
    check (outcome in ('pending','approved','declined')),
  reviewed_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists agent_performance_reviews_agent_date_idx
  on public.agent_performance_reviews(agent_id, review_date desc);

create table if not exists public.agent_rank_history (
  id uuid primary key default gen_random_uuid(),
  agent_id uuid not null references public.agents(id) on delete cascade,
  old_rank text,
  new_rank text not null,
  changed_by uuid references auth.users(id) on delete set null,
  changed_at timestamptz not null default now()
);
create index if not exists agent_rank_history_agent_date_idx
  on public.agent_rank_history(agent_id, changed_at desc);

alter table public.agent_activities enable row level security;
alter table public.agent_performance_reviews enable row level security;
alter table public.agent_rank_history enable row level security;

drop policy if exists "agents submit own activities" on public.agent_activities;
create policy "agents submit own activities" on public.agent_activities
for insert to authenticated
with check (agent_id = public.current_agent_id() and submitted_by = auth.uid());

drop policy if exists "agents read own activities" on public.agent_activities;
create policy "agents read own activities" on public.agent_activities
for select to authenticated
using (agent_id = public.current_agent_id());

drop policy if exists "admins manage activities" on public.agent_activities;
create policy "admins manage activities" on public.agent_activities
for all to authenticated
using (public.current_user_role() = 'admin')
with check (public.current_user_role() = 'admin');

drop policy if exists "admins manage performance reviews" on public.agent_performance_reviews;
create policy "admins manage performance reviews" on public.agent_performance_reviews
for all to authenticated
using (public.current_user_role() = 'admin')
with check (public.current_user_role() = 'admin');

drop policy if exists "admins read rank history" on public.agent_rank_history;
create policy "admins read rank history" on public.agent_rank_history
for select to authenticated
using (public.current_user_role() = 'admin');

create or replace function public.record_agent_rank_change()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if new.rank is distinct from old.rank then
    insert into public.agent_rank_history(agent_id, old_rank, new_rank, changed_by)
    values (new.id, old.rank, new.rank, auth.uid());
  end if;
  return new;
end;
$$;

drop trigger if exists agent_rank_history_trigger on public.agents;
create trigger agent_rank_history_trigger
after update of rank on public.agents
for each row execute function public.record_agent_rank_change();

commit;
