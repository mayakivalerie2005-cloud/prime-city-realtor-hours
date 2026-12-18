-- PRIME CITY: configurable daily confirmed-sale limits by rank.
-- NULL means unlimited. Changes are stored centrally and used by the portal and database enforcement.

begin;

create table if not exists public.agent_daily_sales_limits (
  rank text primary key check (rank in ('Junior Estate Agent','Estate Agent','Senior Estate Agent','Head of Real Estate')),
  daily_limit integer null check (daily_limit is null or daily_limit >= 1),
  updated_at timestamptz not null default now(),
  updated_by uuid null references auth.users(id) on delete set null
);

insert into public.agent_daily_sales_limits(rank,daily_limit)
values
 ('Junior Estate Agent',2),
 ('Estate Agent',3),
 ('Senior Estate Agent',4),
 ('Head of Real Estate',null)
on conflict (rank) do nothing;

alter table public.agent_daily_sales_limits enable row level security;

drop policy if exists "Authenticated staff can read daily sales limits" on public.agent_daily_sales_limits;
create policy "Authenticated staff can read daily sales limits"
on public.agent_daily_sales_limits for select to authenticated
using (exists (select 1 from public.profiles p where p.user_id=auth.uid()));

revoke all on public.agent_daily_sales_limits from anon, authenticated;
grant select on public.agent_daily_sales_limits to authenticated;

create or replace function public.admin_update_agent_daily_sales_limit(
  p_rank text,
  p_daily_limit integer
)
returns void
language plpgsql
security definer
set search_path=public
as $$
begin
  if auth.uid() is null or not exists (
    select 1 from public.profiles where user_id=auth.uid() and role='admin'
  ) then
    raise exception 'Administrator access required to change daily sales limits.';
  end if;

  if p_rank not in ('Junior Estate Agent','Estate Agent','Senior Estate Agent','Head of Real Estate') then
    raise exception 'Invalid agent rank.';
  end if;

  if p_daily_limit is not null and p_daily_limit < 1 then
    raise exception 'Daily limit must be at least 1, or NULL for unlimited.';
  end if;

  insert into public.agent_daily_sales_limits(rank,daily_limit,updated_at,updated_by)
  values(p_rank,p_daily_limit,now(),auth.uid())
  on conflict(rank) do update
    set daily_limit=excluded.daily_limit,
        updated_at=now(),
        updated_by=auth.uid();
end;
$$;

revoke all on function public.admin_update_agent_daily_sales_limit(text,integer) from public;
grant execute on function public.admin_update_agent_daily_sales_limit(text,integer) to authenticated;

create or replace function public.enforce_agent_daily_sales_limit()
returns trigger
language plpgsql
security definer
set search_path=public
as $$
declare
  v_rank text;
  v_limit integer;
  v_count integer;
  v_check_limit boolean := false;
begin
  if new.status <> 'sold' then
    return new;
  end if;

  if tg_op = 'INSERT' then
    v_check_limit := true;
  elsif old.status is distinct from 'sold'
     or old.agent_id is distinct from new.agent_id
     or old.sold_at is distinct from new.sold_at then
    v_check_limit := true;
  end if;

  if v_check_limit then
    select rank into v_rank
    from public.agents
    where id=new.agent_id and active=true and deleted_at is null;

    if v_rank is null then
      raise exception 'The selected agent is not active or has no rank.';
    end if;

    select daily_limit into v_limit
    from public.agent_daily_sales_limits
    where rank=v_rank;

    if v_limit is not null then
      select count(*) into v_count
      from public.sales s
      where s.agent_id=new.agent_id
        and s.sold_at=new.sold_at
        and s.status='sold'
        and (tg_op='INSERT' or s.id<>new.id);

      if v_count >= v_limit then
        raise exception 'Daily sales limit reached for %: maximum % confirmed sold properties per day.',v_rank,v_limit;
      end if;
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists enforce_agent_daily_sales_limit on public.sales;
create trigger enforce_agent_daily_sales_limit
before insert or update of status,agent_id,sold_at on public.sales
for each row execute function public.enforce_agent_daily_sales_limit();

commit;
