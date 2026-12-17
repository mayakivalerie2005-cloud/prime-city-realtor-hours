-- PRIME CITY Property Tax Portal: additive schema scaffold.
-- Review against the LIVE Supabase schema and test in staging before applying.
-- Uses the existing Supabase Auth users, profiles and agents tables.
-- Standard weekly rate: 3% of original purchase price. Each obligation stores
-- its own rate and amount so later rate changes do not rewrite history.

alter table public.profiles
  add column if not exists staff_role text;

alter table public.profiles
  drop constraint if exists profiles_staff_role_check;

alter table public.profiles
  add constraint profiles_staff_role_check
  check (
    staff_role is null
    or staff_role in (
      'Junior Estate Agent',
      'Estate Agent',
      'Senior Estate Agent',
      'Head of Real Estate'
    )
  );

create or replace function public.current_staff_role()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    p.staff_role,
    case when p.role = 'agent' then a.rank else null end
  )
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
  check (
    (status = 'active' and approved_by is not null and approved_at is not null)
    or status <> 'active'
  )
);

create index if not exists properties_district_status_idx
  on public.properties(district, status);
create index if not exists properties_owner_ic_idx
  on public.properties(owner_ic_number);

create table if not exists public.property_tax_obligations (
  id uuid primary key default gen_random_uuid(),
  property_id uuid not null references public.properties(id) on delete restrict,
  period_start date not null,
  period_end date not null,
  due_date date not null,
  tax_rate numeric(5,4) not null default 0.0300
    check (tax_rate > 0 and tax_rate <= 1),
  amount_due numeric(14,2) not null check (amount_due > 0),
  status text not null default 'due'
    check (status in ('due','payment_pending_approval','paid','overdue','waived')),
  created_at timestamptz not null default now(),
  unique(property_id, period_start),
  check (period_end >= period_start)
);

create index if not exists property_tax_due_status_idx
  on public.property_tax_obligations(due_date, status);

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
  on public.property_tax_payments(obligation_id, status);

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

-- RLS is enabled immediately. Fine-grained write policies and approval RPCs
-- must be added and tested before the app is allowed to write official records.
alter table public.properties enable row level security;
alter table public.property_tax_obligations enable row level security;
alter table public.property_tax_payments enable row level security;
alter table public.property_appointments enable row level security;
alter table public.property_audit_log enable row level security;

-- Staff may read the operational register. These policies intentionally do
-- not grant write access; official changes must go through approved RPCs.
drop policy if exists "staff read properties" on public.properties;
create policy "staff read properties"
  on public.properties for select to authenticated
  using (public.current_user_role() in ('admin','agent'));

drop policy if exists "staff read tax obligations" on public.property_tax_obligations;
create policy "staff read tax obligations"
  on public.property_tax_obligations for select to authenticated
  using (public.current_user_role() in ('admin','agent'));

drop policy if exists "staff read tax payments" on public.property_tax_payments;
create policy "staff read tax payments"
  on public.property_tax_payments for select to authenticated
  using (public.current_user_role() in ('admin','agent'));

drop policy if exists "staff manage appointments" on public.property_appointments;
create policy "staff manage appointments"
  on public.property_appointments for all to authenticated
  using (public.current_user_role() in ('admin','agent'))
  with check (public.current_user_role() in ('admin','agent'));

drop policy if exists "staff read property audit" on public.property_audit_log;
create policy "staff read property audit"
  on public.property_audit_log for select to authenticated
  using (
    public.current_user_role() = 'admin'
    or public.current_staff_role() in ('Head of Real Estate','Senior Estate Agent')
  );

-- IMPORTANT: No browser-side INSERT/UPDATE/DELETE policies are created for
-- properties, obligations, payments or audit logs in this scaffold.
-- Next implementation step: SECURITY DEFINER submission and approval RPCs
-- that validate the actor, prohibit self-approval, apply approved changes
-- atomically, and append immutable audit records.
