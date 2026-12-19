-- PRIME CITY: performance-based weekly Property Manager salary.
-- Range: $500,000 to $1,000,000. A new manager starts at the midpoint
-- ($750,000) until the first recorded performance review.
begin;

create or replace function public.property_manager_salary_from_score(p_score numeric)
returns numeric
language sql
immutable
as $$
  select case
    when p_score is null then 750000::numeric
    else round((500000 + greatest(1,least(5,p_score)-1)*125000)/1000)*1000
  end;
$$;

create or replace function public.apply_property_manager_performance_salary()
returns trigger
language plpgsql
security definer
set search_path=public
as $$
declare
  v_average numeric;
  v_salary numeric;
  v_week_start date := (now() at time zone 'Africa/Lagos')::date
    - (extract(isodow from (now() at time zone 'Africa/Lagos')::date)::integer - 1);
begin
  v_average := (
    new.customer_service + new.issue_resolution + new.record_keeping
    + new.reliability + new.professionalism
  )::numeric / 5;
  v_salary := public.property_manager_salary_from_score(v_average);

  insert into public.property_manager_pay_settings(agent_id,weekly_salary,active,updated_at,updated_by)
  values(new.agent_id,v_salary,true,now(),new.reviewed_by)
  on conflict(agent_id) do update
    set weekly_salary=excluded.weekly_salary,
        active=true,
        updated_at=now(),
        updated_by=excluded.updated_by;

  -- Update only this week's unpaid statement. Paid statements are immutable.
  update public.property_manager_payroll_rows
  set base_salary=v_salary
  where agent_id=new.agent_id
    and week_start=v_week_start
    and payment_status='unpaid';

  return new;
end;
$$;

drop trigger if exists property_manager_performance_salary on public.property_manager_reviews;
create trigger property_manager_performance_salary
after insert on public.property_manager_reviews
for each row execute function public.apply_property_manager_performance_salary();

-- Existing active Property Managers without a review start at the midpoint.
-- Those with reviews are assigned a salary from their latest review score.
insert into public.property_manager_pay_settings(agent_id,weekly_salary,active,updated_at,updated_by)
select a.id,
       coalesce(public.property_manager_salary_from_score((
         r.customer_service+r.issue_resolution+r.record_keeping+
         r.reliability+r.professionalism
       )::numeric/5),750000),
       true,now(),r.reviewed_by
from public.agents a
left join lateral (
  select pmr.*
  from public.property_manager_reviews pmr
  where pmr.agent_id=a.id
  order by pmr.review_date desc,pmr.created_at desc
  limit 1
) r on true
where a.active=true and a.deleted_at is null
  and (a.rank='Property Manager' or coalesce(a.additional_roles,'{}'::text[]) @> array['Property Manager']::text[])
on conflict(agent_id) do update
set weekly_salary=excluded.weekly_salary,
    active=true,
    updated_at=now(),
    updated_by=excluded.updated_by;

-- Future Property Manager assignments receive the midpoint until reviewed.
create or replace function public.set_default_property_manager_salary()
returns trigger
language plpgsql
security definer
set search_path=public
as $$
begin
  if new.deleted_at is null and new.active=true
     and (new.rank='Property Manager'
       or coalesce(new.additional_roles,'{}'::text[]) @> array['Property Manager']::text[]) then
    insert into public.property_manager_pay_settings(agent_id,weekly_salary,active,updated_by)
    values(new.id,750000,true,null)
    on conflict(agent_id) do nothing;
  end if;
  return new;
end;
$$;

drop trigger if exists property_manager_default_salary on public.agents;
create trigger property_manager_default_salary
after insert or update of rank,additional_roles,active,deleted_at
on public.agents
for each row execute function public.set_default_property_manager_salary();

commit;
