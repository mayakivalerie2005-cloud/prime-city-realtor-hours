-- PRIME CITY Property Manager department, homeowner support workflow and separate salary payroll.
-- Property Managers are staff positions, not sales ranks. No automatic sales promotion or commission.

begin;

-- A Property Manager remains linked to an agent row for the existing staff login model,
-- but the rank value is explicitly excluded from all sales pathways.
alter table public.agents
  add column if not exists department text not null default 'Real Estate';

update public.agents
set department='Property Management'
where rank='Property Manager';

-- Allow the Property Manager staff authority label without granting management approval rights.
create or replace function public.admin_set_staff_role(
  p_user_id uuid,
  p_staff_role text
) returns void
language plpgsql
security definer
set search_path=public
as $$
begin
  if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
    raise exception 'Only an administrator can assign staff roles';
  end if;
  if p_staff_role not in (
    'Junior Estate Agent','Estate Agent','Senior Estate Agent',
    'Property Manager','Head of Real Estate'
  ) then
    raise exception 'Invalid staff role';
  end if;
  if p_staff_role='Property Manager' and not exists (
    select 1 from public.profiles p
    join public.agents a on a.id=p.agent_id
    where p.user_id=p_user_id and a.rank='Property Manager'
  ) then
    raise exception 'Assign the Property Manager position in the Payroll Portal before granting Property Manager authority.';
  end if;
  update public.profiles set staff_role=p_staff_role where user_id=p_user_id;
  if not found then raise exception 'Staff profile not found'; end if;
  insert into public.property_audit_log(actor_user_id,action,details)
  values(auth.uid(),'staff_role_assigned',
    jsonb_build_object('target_user_id',p_user_id,'staff_role',p_staff_role));
end;
$$;
revoke all on function public.admin_set_staff_role(uuid,text) from public,anon;
grant execute on function public.admin_set_staff_role(uuid,text) to authenticated;

-- Property Managers cannot submit sales, even if someone attempts to call the RPC directly.
create or replace function public.submit_property_sale(
  p_property_ref text,
  p_amount numeric,
  p_sold_at date,
  p_agent_id uuid default null
) returns uuid
language plpgsql
security definer
set search_path=public
as $$
declare
  v_role text;
  v_agent_id uuid;
  v_rank text;
  v_sale_id uuid;
begin
  if auth.uid() is null then raise exception 'Please sign in to submit a sale.'; end if;
  select role,agent_id into v_role,v_agent_id
  from public.profiles where user_id=auth.uid();
  if v_role not in ('admin','agent') then raise exception 'Staff access required.'; end if;
  if v_role='agent' then
    v_agent_id:=v_agent_id;
  else
    v_agent_id:=p_agent_id;
  end if;
  if v_agent_id is null then raise exception 'Select the agent responsible for this sale.'; end if;
  select rank into v_rank from public.agents
  where id=v_agent_id and active=true and deleted_at is null;
  if not found then raise exception 'The selected agent is not active.'; end if;
  if v_rank='Property Manager' then
    raise exception 'Property Managers do not sell properties and cannot be assigned sales.';
  end if;
  if length(trim(coalesce(p_property_ref,''))) not between 1 and 120 then
    raise exception 'Enter a property reference (1–120 characters).';
  end if;
  if p_amount is null or p_amount<=0 then raise exception 'Sale amount must be greater than zero.'; end if;
  if p_sold_at is null then raise exception 'Choose the sale date.'; end if;
  insert into public.sales(agent_id,property_ref,amount,sold_at,status)
  values(v_agent_id,trim(p_property_ref),p_amount,p_sold_at,'pending')
  returning id into v_sale_id;
  return v_sale_id;
end;
$$;
revoke all on function public.submit_property_sale(text,numeric,date,uuid) from public,anon;
grant execute on function public.submit_property_sale(text,numeric,date,uuid) to authenticated;

-- Block direct table inserts/updates as well as RPC submissions for Property Managers.
create or replace function public.prevent_property_manager_sales()
returns trigger
language plpgsql
security definer
set search_path=public
as $pm_guard$
begin
  if exists(select 1 from public.agents where id=new.agent_id and rank='Property Manager') then
    raise exception 'Property Managers do not sell properties and cannot be assigned sales.';
  end if;
  return new;
end;
$pm_guard$;
drop trigger if exists prevent_property_manager_sales on public.sales;
create trigger prevent_property_manager_sales
before insert or update of agent_id on public.sales
for each row execute function public.prevent_property_manager_sales();

-- Separate salary settings: no default salary is invented; an administrator sets the agreed amount.
create table if not exists public.property_manager_pay_settings (
  agent_id uuid primary key references public.agents(id) on delete cascade,
  weekly_salary numeric(14,2) not null check(weekly_salary>=0),
  active boolean not null default true,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id) on delete set null
);

create table if not exists public.property_manager_payroll_rows (
  id uuid primary key default gen_random_uuid(),
  week_start date not null,
  week_end date not null,
  agent_id uuid not null references public.agents(id) on delete restrict,
  base_salary numeric(14,2) not null check(base_salary>=0),
  bonus_amount numeric(14,2) not null default 0 check(bonus_amount>=0),
  bonus_reason text,
  total_amount numeric(14,2) generated always as (base_salary+bonus_amount) stored,
  payment_status text not null default 'unpaid' check(payment_status in ('unpaid','paid')),
  paid_at timestamptz,
  paid_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  unique(week_start,agent_id),
  check(week_end=week_start+6)
);
create index if not exists property_manager_payroll_week_idx
  on public.property_manager_payroll_rows(week_start desc,payment_status);

alter table public.property_manager_pay_settings enable row level security;
alter table public.property_manager_payroll_rows enable row level security;

drop policy if exists "admins manage property manager pay settings" on public.property_manager_pay_settings;
create policy "admins manage property manager pay settings"
on public.property_manager_pay_settings for all to authenticated
using(public.current_user_role()='admin')
with check(public.current_user_role()='admin');

drop policy if exists "admins and managers read manager payroll" on public.property_manager_payroll_rows;
create policy "admins and managers read manager payroll"
on public.property_manager_payroll_rows for select to authenticated
using(public.current_user_role()='admin' or agent_id=public.current_agent_id());

grant select on public.property_manager_payroll_rows to authenticated;
revoke all on public.property_manager_pay_settings from anon,authenticated;
grant select on public.property_manager_pay_settings to authenticated;

create or replace function public.admin_set_property_manager_salary(
  p_agent_id uuid,
  p_weekly_salary numeric
) returns void
language plpgsql security definer set search_path=public as $$
begin
  if public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators can set Property Manager salaries.';
  end if;
  if p_weekly_salary is null or p_weekly_salary<0 then
    raise exception 'Weekly salary must be zero or greater.';
  end if;
  if not exists(select 1 from public.agents where id=p_agent_id and rank='Property Manager' and deleted_at is null) then
    raise exception 'Select an active Property Manager.';
  end if;
  insert into public.property_manager_pay_settings(agent_id,weekly_salary,active,updated_by)
  values(p_agent_id,p_weekly_salary,true,auth.uid())
  on conflict(agent_id) do update set weekly_salary=excluded.weekly_salary,
    active=true,updated_at=now(),updated_by=auth.uid();
end;
$$;

create or replace function public.admin_generate_property_manager_payroll()
returns jsonb
language plpgsql security definer set search_path=public as $$
declare
  v_today date := (now() at time zone 'Africa/Lagos')::date;
  v_start date;
  v_end date;
  v_count integer;
begin
  if auth.role() is distinct from 'service_role'
     and public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators or the payroll service can generate Property Manager payroll.';
  end if;
  v_start:=v_today-(extract(isodow from v_today)::integer-1);
  v_end:=v_start+6;
  insert into public.property_manager_payroll_rows(week_start,week_end,agent_id,base_salary)
  select v_start,v_end,a.id,s.weekly_salary
  from public.agents a
  join public.property_manager_pay_settings s on s.agent_id=a.id and s.active=true
  where a.rank='Property Manager' and a.active=true and a.deleted_at is null
  on conflict(week_start,agent_id) do update
    set base_salary=excluded.base_salary
    where public.property_manager_payroll_rows.payment_status='unpaid';
  get diagnostics v_count=row_count;
  return jsonb_build_object('success',true,'week_start',v_start,'week_end',v_end,'rows_created',v_count);
end;
$$;

create or replace function public.admin_add_property_manager_bonus(
  p_payroll_row_id uuid,
  p_bonus_amount numeric,
  p_reason text
) returns void
language plpgsql security definer set search_path=public as $$
begin
  if public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators can authorise Property Manager bonuses.';
  end if;
  if p_bonus_amount is null or p_bonus_amount<0 then raise exception 'Bonus must be zero or greater.'; end if;
  if p_bonus_amount>0 and length(trim(coalesce(p_reason,'')))<3 then
    raise exception 'Enter a reason for the performance bonus.';
  end if;
  update public.property_manager_payroll_rows
  set bonus_amount=p_bonus_amount,bonus_reason=nullif(trim(coalesce(p_reason,'')),'')
  where id=p_payroll_row_id and payment_status='unpaid';
  if not found then raise exception 'Unpaid Property Manager payroll row not found.'; end if;
end;
$$;

create or replace function public.admin_mark_property_manager_paid(p_payroll_row_id uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
  if public.current_user_role() is distinct from 'admin' then raise exception 'Administrator access required.'; end if;
  update public.property_manager_payroll_rows set payment_status='paid',paid_at=now(),paid_by=auth.uid()
  where id=p_payroll_row_id and payment_status='unpaid';
  if not found then raise exception 'Unpaid Property Manager payroll row not found.'; end if;
end;
$$;

grant execute on function public.admin_set_property_manager_salary(uuid,numeric) to authenticated;
grant execute on function public.admin_generate_property_manager_payroll() to authenticated;
grant execute on function public.admin_add_property_manager_bonus(uuid,numeric,text) to authenticated;
grant execute on function public.admin_mark_property_manager_paid(uuid) to authenticated;

-- Monthly management reviews are separate from sales-based promotion assessments.
create table if not exists public.property_manager_reviews (
  id uuid primary key default gen_random_uuid(),
  agent_id uuid not null references public.agents(id) on delete cascade,
  review_date date not null default (now() at time zone 'Africa/Lagos')::date,
  customer_service integer not null check(customer_service between 1 and 5),
  issue_resolution integer not null check(issue_resolution between 1 and 5),
  record_keeping integer not null check(record_keeping between 1 and 5),
  reliability integer not null check(reliability between 1 and 5),
  professionalism integer not null check(professionalism between 1 and 5),
  strengths text,
  improvements text,
  management_notes text,
  reviewed_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.property_manager_reviews enable row level security;
drop policy if exists "admins manage property manager reviews" on public.property_manager_reviews;
create policy "admins manage property manager reviews" on public.property_manager_reviews
for all to authenticated using(public.current_user_role()='admin')
with check(public.current_user_role()='admin');
drop policy if exists "property managers read own reviews" on public.property_manager_reviews;
create policy "property managers read own reviews" on public.property_manager_reviews
for select to authenticated using(agent_id=public.current_agent_id());
grant select on public.property_manager_reviews to authenticated;

-- Homeowner support queue: PMs may create and work requests; management retains sensitive approvals.
create table if not exists public.property_manager_requests (
  id uuid primary key default gen_random_uuid(),
  property_id uuid references public.properties(id) on delete set null,
  request_type text not null check(request_type in ('homeowner_query','upgrade','interior_change','ownership_transfer','inspection','tax_assistance','complaint','other')),
  subject text not null check(length(trim(subject)) between 3 and 160),
  details text not null check(length(trim(details)) between 3 and 4000),
  priority text not null default 'normal' check(priority in ('low','normal','high','urgent')),
  status text not null default 'open' check(status in ('open','in_progress','awaiting_management','resolved','closed')),
  submitted_by uuid not null references auth.users(id),
  assigned_to uuid references public.agents(id) on delete set null,
  resolution text,
  resolved_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists property_manager_requests_status_idx
  on public.property_manager_requests(status,priority,created_at desc);

alter table public.property_manager_requests enable row level security;
drop policy if exists "property managers and management read support requests" on public.property_manager_requests;
create policy "property managers and management read support requests"
on public.property_manager_requests for select to authenticated
using(public.current_user_role()='admin' or public.current_staff_role() in ('Property Manager','Head of Real Estate') or submitted_by=auth.uid());
drop policy if exists "property managers submit support requests" on public.property_manager_requests;
create policy "property managers submit support requests"
on public.property_manager_requests for insert to authenticated
with check(public.current_user_role()='agent' and public.current_staff_role()='Property Manager' and submitted_by=auth.uid());
drop policy if exists "property managers update assigned support requests" on public.property_manager_requests;
create policy "property managers update assigned support requests"
on public.property_manager_requests for update to authenticated
using(public.current_staff_role()='Property Manager' and (assigned_to=public.current_agent_id() or submitted_by=auth.uid()))
with check(public.current_staff_role()='Property Manager' and (assigned_to=public.current_agent_id() or submitted_by=auth.uid()));
drop policy if exists "management manage support requests" on public.property_manager_requests;
create policy "management manage support requests"
on public.property_manager_requests for all to authenticated
using(public.current_user_role()='admin' or public.current_staff_role()='Head of Real Estate')
with check(public.current_user_role()='admin' or public.current_staff_role()='Head of Real Estate');
grant select,insert,update on public.property_manager_requests to authenticated;

commit;
