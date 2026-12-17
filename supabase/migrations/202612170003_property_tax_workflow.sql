-- PRIME CITY Property & Tax: first secure workflow migration.
-- Additive only. Uses existing profiles/auth/agents. No payroll tables are changed.
-- Tax rule: 3% of original purchase price for each 7-day obligation period.
-- First period begins on purchase date and is due 7 days later.

begin;

alter table public.profiles add column if not exists staff_role text;
alter table public.profiles drop constraint if exists profiles_staff_role_check;
alter table public.profiles add constraint profiles_staff_role_check
  check (staff_role is null or staff_role in (
    'Junior Estate Agent','Estate Agent','Senior Estate Agent','Head of Real Estate'
  ));

create or replace function public.current_staff_role()
returns text language sql stable security definer set search_path = public
as $$
  select coalesce(p.staff_role, case when p.role = 'agent' then a.rank else null end)
  from public.profiles p
  left join public.agents a on a.id = p.agent_id
  where p.user_id = auth.uid()
$$;

create table if not exists public.properties (
  id uuid primary key default gen_random_uuid(),
  property_ref text not null unique,
  district smallint not null check (district between 1 and 6),
  address text not null,
  owner_ic_name text not null,
  owner_ic_number text not null,
  owner_discord_id text,
  purchase_price numeric(14,2) not null check (purchase_price > 0),
  purchased_on date not null,
  status text not null default 'pending'
    check (status in ('pending','active','rejected','transferred','archived')),
  submitted_by uuid not null references auth.users(id),
  approved_by uuid references auth.users(id),
  approved_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((status = 'active' and approved_by is not null and approved_at is not null) or status <> 'active')
);
create index if not exists properties_district_status_idx on public.properties(district,status);
create index if not exists properties_owner_discord_idx on public.properties(owner_discord_id);

create table if not exists public.property_tax_obligations (
  id uuid primary key default gen_random_uuid(),
  property_id uuid not null references public.properties(id) on delete restrict,
  period_start date not null,
  period_end date not null,
  due_date date not null,
  tax_rate numeric(5,4) not null default 0.0300 check (tax_rate > 0 and tax_rate <= 1),
  amount_due numeric(14,2) not null check (amount_due > 0),
  status text not null default 'due'
    check (status in ('due','payment_pending_approval','paid','overdue','waived')),
  created_at timestamptz not null default now(),
  unique(property_id,period_start),
  check (period_end >= period_start)
);
create index if not exists property_tax_due_status_idx on public.property_tax_obligations(due_date,status);

create table if not exists public.property_tax_payments (
  id uuid primary key default gen_random_uuid(),
  obligation_id uuid not null references public.property_tax_obligations(id) on delete restrict,
  amount_received numeric(14,2) not null check (amount_received > 0),
  received_at timestamptz not null default now(),
  payment_reference text,
  submitted_by uuid not null references auth.users(id),
  status text not null default 'pending_approval'
    check (status in ('pending_approval','approved','rejected')),
  reviewed_by uuid references auth.users(id),
  reviewed_at timestamptz,
  rejection_reason text,
  created_at timestamptz not null default now(),
  check (reviewed_by is null or reviewed_by <> submitted_by)
);
create index if not exists property_tax_payments_obligation_idx
  on public.property_tax_payments(obligation_id,status);

create table if not exists public.property_appointments (
  id uuid primary key default gen_random_uuid(),
  property_id uuid references public.properties(id) on delete restrict,
  obligation_id uuid references public.property_tax_obligations(id) on delete restrict,
  owner_name text not null,
  owner_discord_id text,
  scheduled_at timestamptz not null,
  assigned_agent_id uuid references public.agents(id),
  status text not null default 'requested'
    check (status in ('requested','booked','confirmed','completed','cancelled','missed')),
  discord_ticket_id text,
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  check (property_id is not null or obligation_id is not null)
);

create table if not exists public.property_audit_log (
  id uuid primary key default gen_random_uuid(),
  actor_user_id uuid references auth.users(id),
  property_id uuid references public.properties(id) on delete restrict,
  obligation_id uuid references public.property_tax_obligations(id) on delete restrict,
  payment_id uuid references public.property_tax_payments(id) on delete restrict,
  action text not null,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

alter table public.properties enable row level security;
alter table public.property_tax_obligations enable row level security;
alter table public.property_tax_payments enable row level security;
alter table public.property_appointments enable row level security;
alter table public.property_audit_log enable row level security;

drop policy if exists "property staff read" on public.properties;
create policy "property staff read" on public.properties for select to authenticated
  using (public.current_user_role() in ('admin','agent'));
drop policy if exists "tax obligation staff read" on public.property_tax_obligations;
create policy "tax obligation staff read" on public.property_tax_obligations for select to authenticated
  using (public.current_user_role() in ('admin','agent'));
drop policy if exists "tax payment staff read" on public.property_tax_payments;
create policy "tax payment staff read" on public.property_tax_payments for select to authenticated
  using (public.current_user_role() in ('admin','agent'));
drop policy if exists "appointment staff access" on public.property_appointments;
create policy "appointment staff access" on public.property_appointments for all to authenticated
  using (public.current_user_role() in ('admin','agent'))
  with check (public.current_user_role() in ('admin','agent'));
drop policy if exists "property audit authorised read" on public.property_audit_log;
create policy "property audit authorised read" on public.property_audit_log for select to authenticated
  using (public.current_user_role()='admin'
    or public.current_staff_role() in ('Head of Real Estate','Senior Estate Agent'));

-- Property registration is submitted into a pending queue; no direct table writes.
create or replace function public.submit_property(
  p_property_ref text, p_district smallint, p_address text,
  p_owner_ic_name text, p_owner_ic_number text, p_owner_discord_id text,
  p_purchase_price numeric, p_purchased_on date
) returns uuid language plpgsql security definer set search_path = public
as $$
declare v_id uuid;
begin
  if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
    raise exception 'Staff sign-in required';
  end if;
  if length(trim(coalesce(p_property_ref,''))) = 0
     or length(trim(coalesce(p_address,''))) = 0
     or length(trim(coalesce(p_owner_ic_name,''))) = 0
     or length(trim(coalesce(p_owner_ic_number,''))) = 0
     or p_district not between 1 and 6 or p_purchase_price <= 0 or p_purchased_on is null then
    raise exception 'Complete all required property details';
  end if;
  insert into public.properties(property_ref,district,address,owner_ic_name,owner_ic_number,
    owner_discord_id,purchase_price,purchased_on,submitted_by)
  values(trim(p_property_ref),p_district,trim(p_address),trim(p_owner_ic_name),
    trim(p_owner_ic_number),nullif(trim(coalesce(p_owner_discord_id,'')),''),p_purchase_price,
    p_purchased_on,auth.uid())
  returning id into v_id;
  insert into public.property_audit_log(actor_user_id,property_id,action,details)
  values(auth.uid(),v_id,'property_submitted',jsonb_build_object('property_ref',p_property_ref));
  return v_id;
end $$;

-- Only named senior roles approve. A submitter cannot approve their own record.
create or replace function public.review_property(p_property_id uuid,p_approve boolean,p_reason text default null)
returns void language plpgsql security definer set search_path = public
as $$
declare v_property public.properties%rowtype;
begin
  if auth.uid() is null or public.current_staff_role() not in ('Head of Real Estate','Senior Estate Agent') then
    raise exception 'Only Head of Real Estate or Senior Estate Agent can review properties';
  end if;
  select * into v_property from public.properties where id=p_property_id for update;
  if not found or v_property.status <> 'pending' then raise exception 'Property is not awaiting review'; end if;
  if v_property.submitted_by=auth.uid() then raise exception 'You cannot approve your own submission'; end if;
  if p_approve then
    update public.properties set status='active',approved_by=auth.uid(),approved_at=now(),updated_at=now()
      where id=p_property_id;
    insert into public.property_tax_obligations(property_id,period_start,period_end,due_date,tax_rate,amount_due)
    values(p_property_id,v_property.purchased_on,v_property.purchased_on+6,
      v_property.purchased_on+7,0.0300,round(v_property.purchase_price*0.03,2))
    on conflict(property_id,period_start) do nothing;
  else
    update public.properties set status='rejected',updated_at=now() where id=p_property_id;
  end if;
  insert into public.property_audit_log(actor_user_id,property_id,action,details)
  values(auth.uid(),p_property_id,case when p_approve then 'property_approved' else 'property_rejected' end,
    jsonb_build_object('reason',nullif(trim(coalesce(p_reason,'')),'')));
end $$;

create or replace function public.submit_property_tax_payment(
  p_obligation_id uuid,p_amount numeric,p_payment_reference text default null
) returns uuid language plpgsql security definer set search_path = public
as $$
declare v_id uuid;
begin
  if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
    raise exception 'Staff sign-in required';
  end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Payment amount must be greater than zero'; end if;
  if not exists(select 1 from public.property_tax_obligations where id=p_obligation_id and status in ('due','overdue','payment_pending_approval')) then
    raise exception 'Tax obligation not found or not payable';
  end if;
  insert into public.property_tax_payments(obligation_id,amount_received,payment_reference,submitted_by)
  values(p_obligation_id,p_amount,nullif(trim(coalesce(p_payment_reference,'')),'')) returning id into v_id;
  update public.property_tax_obligations set status='payment_pending_approval' where id=p_obligation_id and status<>'paid';
  insert into public.property_audit_log(actor_user_id,obligation_id,payment_id,action,details)
  values(auth.uid(),p_obligation_id,v_id,'payment_submitted',jsonb_build_object('amount',p_amount));
  return v_id;
end $$;

create or replace function public.review_property_tax_payment(
  p_payment_id uuid,p_approve boolean,p_reason text default null
) returns void language plpgsql security definer set search_path = public
as $$
declare v_payment public.property_tax_payments%rowtype;
declare v_due numeric(14,2);
declare v_paid numeric(14,2);
declare v_obligation_id uuid;
begin
  if auth.uid() is null or public.current_staff_role() not in ('Head of Real Estate','Senior Estate Agent') then
    raise exception 'Only Head of Real Estate or Senior Estate Agent can approve payments';
  end if;
  select * into v_payment from public.property_tax_payments where id=p_payment_id for update;
  if not found or v_payment.status <> 'pending_approval' then raise exception 'Payment is not awaiting review'; end if;
  if v_payment.submitted_by=auth.uid() then raise exception 'You cannot approve your own payment submission'; end if;
  v_obligation_id:=v_payment.obligation_id;
  if p_approve then
    update public.property_tax_payments set status='approved',reviewed_by=auth.uid(),reviewed_at=now(),rejection_reason=null
      where id=p_payment_id;
    select amount_due into v_due from public.property_tax_obligations where id=v_obligation_id;
    select coalesce(sum(amount_received),0) into v_paid from public.property_tax_payments
      where obligation_id=v_obligation_id and status='approved';
    update public.property_tax_obligations set status=case when v_paid>=v_due then 'paid' else 'due' end
      where id=v_obligation_id;
  else
    update public.property_tax_payments set status='rejected',reviewed_by=auth.uid(),reviewed_at=now(),
      rejection_reason=nullif(trim(coalesce(p_reason,'')),'') where id=p_payment_id;
    update public.property_tax_obligations set status=case when due_date<current_date then 'overdue' else 'due' end
      where id=v_obligation_id and status<>'paid';
  end if;
  insert into public.property_audit_log(actor_user_id,obligation_id,payment_id,action,details)
  values(auth.uid(),v_obligation_id,p_payment_id,
    case when p_approve then 'payment_approved' else 'payment_rejected' end,
    jsonb_build_object('reason',nullif(trim(coalesce(p_reason,'')),''),'amount',v_payment.amount_received));
end $$;

revoke all on function public.submit_property(text,smallint,text,text,text,text,numeric,date) from public;
revoke all on function public.review_property(uuid,boolean,text) from public;
revoke all on function public.submit_property_tax_payment(uuid,numeric,text) from public;
revoke all on function public.review_property_tax_payment(uuid,boolean,text) from public;
grant execute on function public.submit_property(text,smallint,text,text,text,text,numeric,date) to authenticated;
grant execute on function public.review_property(uuid,boolean,text) to authenticated;
grant execute on function public.submit_property_tax_payment(uuid,numeric,text) to authenticated;
grant execute on function public.review_property_tax_payment(uuid,boolean,text) to authenticated;

commit;
