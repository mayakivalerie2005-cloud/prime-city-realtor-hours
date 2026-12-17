-- PRIME CITY: weekly automatic agent promotion assessments.
-- Runs Sundays at 20:00 WAT (19:00 UTC). Uses confirmed sales only.
begin;

create table if not exists public.agent_promotion_assessments (
  id uuid primary key default gen_random_uuid(),
  agent_id uuid not null references public.agents(id) on delete cascade,
  assessment_date date not null,
  period_start date not null,
  period_end date not null,
  rank_at_assessment text not null,
  sold_count_7d integer not null default 0,
  sales_value_7d numeric(14,2) not null default 0,
  sold_count_30d integer not null default 0,
  sales_value_30d numeric(14,2) not null default 0,
  weekly_target integer not null default 0,
  thirty_day_target integer not null default 0,
  eligible boolean not null default false,
  outcome text not null default 'pending'
    check (outcome in ('pending','approved','declined','not_eligible')),
  decided_by uuid references auth.users(id) on delete set null,
  decided_at timestamptz,
  next_assessment_date date not null,
  created_at timestamptz not null default now(),
  unique(agent_id, assessment_date)
);
create index if not exists agent_promotion_assessments_agent_date_idx
  on public.agent_promotion_assessments(agent_id, assessment_date desc);

alter table public.agent_promotion_assessments enable row level security;
drop policy if exists "agents read own promotion assessments" on public.agent_promotion_assessments;
create policy "agents read own promotion assessments" on public.agent_promotion_assessments
for select to authenticated using (agent_id = public.current_agent_id());
drop policy if exists "admins manage promotion assessments" on public.agent_promotion_assessments;
create policy "admins manage promotion assessments" on public.agent_promotion_assessments
for all to authenticated using (public.current_user_role() = 'admin')
with check (public.current_user_role() = 'admin');

grant select on public.agent_promotion_assessments to authenticated;
grant all privileges on public.agent_promotion_assessments to service_role;

create or replace function public.run_weekly_agent_promotion_assessments()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today date := (now() at time zone 'Africa/Lagos')::date;
  v_start date := v_today - 6;
  v_count integer := 0;
  a record;
  v_weekly integer;
  v_monthly integer;
  v_week_value numeric(14,2);
  v_month_value numeric(14,2);
  v_week_target integer;
  v_month_target integer;
  v_eligible boolean;
begin
  for a in
    select id, rank from public.agents
    where coalesce(active,true) = true and deleted_at is null
      and rank in ('Junior Estate Agent','Estate Agent','Senior Estate Agent')
  loop
    select count(*)::integer, coalesce(sum(amount),0)
      into v_weekly,v_week_value
      from public.sales
      where agent_id=a.id and status='sold'
        and sold_at >= v_start and sold_at <= v_today;

    select count(*)::integer, coalesce(sum(amount),0)
      into v_monthly,v_month_value
      from public.sales
      where agent_id=a.id and status='sold'
        and sold_at >= v_today - 29 and sold_at <= v_today;

    v_week_target := case a.rank
      when 'Junior Estate Agent' then 2
      when 'Estate Agent' then 3
      else 0 end;
    v_month_target := case a.rank
      when 'Junior Estate Agent' then 8
      when 'Estate Agent' then 12
      else 0 end;
    v_eligible := v_week_target > 0
      and v_weekly >= v_week_target
      and v_monthly >= v_month_target;

    insert into public.agent_promotion_assessments(
      agent_id,assessment_date,period_start,period_end,rank_at_assessment,
      sold_count_7d,sales_value_7d,sold_count_30d,sales_value_30d,
      weekly_target,thirty_day_target,eligible,outcome,next_assessment_date
    ) values (
      a.id,v_today,v_start,v_today,a.rank,
      v_weekly,v_week_value,v_monthly,v_month_value,
      v_week_target,v_month_target,v_eligible,
      case when v_eligible then 'pending' else 'not_eligible' end,
      v_today + 7
    )
    on conflict (agent_id,assessment_date) do update set
      period_start=excluded.period_start,period_end=excluded.period_end,
      rank_at_assessment=excluded.rank_at_assessment,
      sold_count_7d=excluded.sold_count_7d,sales_value_7d=excluded.sales_value_7d,
      sold_count_30d=excluded.sold_count_30d,sales_value_30d=excluded.sales_value_30d,
      weekly_target=excluded.weekly_target,thirty_day_target=excluded.thirty_day_target,
      eligible=excluded.eligible,
      outcome=case when public.agent_promotion_assessments.outcome in ('approved','declined')
        then public.agent_promotion_assessments.outcome
        else excluded.outcome end,
      next_assessment_date=excluded.next_assessment_date;
    v_count := v_count + 1;
  end loop;
  return v_count;
end;
$$;

create or replace function public.admin_decide_agent_promotion(
  p_assessment_id uuid,
  p_approve boolean
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_assessment public.agent_promotion_assessments%rowtype;
  v_agent public.agents%rowtype;
  v_new_rank text;
begin
  if public.current_user_role() <> 'admin' then
    raise exception 'Only administrators can decide promotion assessments.';
  end if;
  select * into v_assessment
    from public.agent_promotion_assessments
    where id=p_assessment_id for update;
  if not found then raise exception 'Promotion assessment not found.'; end if;
  if not v_assessment.eligible or v_assessment.outcome <> 'pending' then
    raise exception 'This assessment is not awaiting a promotion decision.';
  end if;
  select * into v_agent from public.agents where id=v_assessment.agent_id for update;
  if not found then raise exception 'Agent record not found.'; end if;
  if p_approve then
    v_new_rank := case v_agent.rank
      when 'Junior Estate Agent' then 'Estate Agent'
      when 'Estate Agent' then 'Senior Estate Agent'
      else null end;
    if v_new_rank is null then raise exception 'This agent is already at the highest rank.'; end if;
    update public.agents set rank=v_new_rank where id=v_agent.id;
  end if;
  update public.agent_promotion_assessments
    set outcome=case when p_approve then 'approved' else 'declined' end,
        decided_by=auth.uid(),decided_at=now()
    where id=p_assessment_id;
  return jsonb_build_object('success',true,'outcome',case when p_approve then 'approved' else 'declined' end,'new_rank',v_new_rank);
end;
$$;

grant execute on function public.run_weekly_agent_promotion_assessments() to service_role;
grant execute on function public.admin_decide_agent_promotion(uuid,boolean) to authenticated;

-- Supabase pg_cron uses UTC. 19:00 UTC is 20:00 WAT.
create extension if not exists pg_cron with schema pg_catalog;
select cron.unschedule(jobid)
from cron.job
where jobname = 'prime-city-weekly-promotion-assessment';
select cron.schedule(
  'prime-city-weekly-promotion-assessment',
  '0 19 * * 0',
  'select public.run_weekly_agent_promotion_assessments();'
);

commit;
