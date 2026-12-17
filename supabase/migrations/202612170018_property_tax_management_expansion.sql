-- PRIME CITY Property & Tax Management expansion.
-- Adds owner management, notes, documents, inspections, disputes, waivers,
-- audit history and secure partial-payment support.

begin;

create table if not exists public.property_notes (
 id uuid primary key default gen_random_uuid(),
 property_id uuid not null references public.properties(id) on delete cascade,
 note text not null check(length(trim(note)) between 1 and 5000),
 visibility text not null default 'staff' check(visibility in ('staff','management')),
 created_by uuid not null references auth.users(id),
 created_at timestamptz not null default now()
);

create table if not exists public.property_documents (
 id uuid primary key default gen_random_uuid(),
 property_id uuid not null references public.properties(id) on delete cascade,
 document_name text not null check(length(trim(document_name)) between 1 and 180),
 document_url text not null check(document_url ~ '^https?://'),
 document_type text not null default 'other',
 uploaded_by uuid not null references auth.users(id),
 created_at timestamptz not null default now()
);

create table if not exists public.property_inspections (
 id uuid primary key default gen_random_uuid(),
 property_id uuid not null references public.properties(id) on delete cascade,
 scheduled_at timestamptz not null,
 inspector_agent_id uuid references public.agents(id),
 status text not null default 'scheduled' check(status in ('scheduled','completed','missed','cancelled')),
 outcome text,
 created_by uuid not null references auth.users(id),
 created_at timestamptz not null default now()
);

create table if not exists public.property_tax_disputes (
 id uuid primary key default gen_random_uuid(),
 obligation_id uuid not null references public.property_tax_obligations(id) on delete cascade,
 reason text not null check(length(trim(reason)) between 1 and 3000),
 status text not null default 'open' check(status in ('open','under_review','resolved','rejected')),
 resolution text,
 submitted_by uuid not null references auth.users(id),
 reviewed_by uuid references auth.users(id),
 reviewed_at timestamptz,
 created_at timestamptz not null default now()
);

create table if not exists public.property_tax_waivers (
 id uuid primary key default gen_random_uuid(),
 obligation_id uuid not null references public.property_tax_obligations(id) on delete cascade,
 amount_waived numeric(14,2) not null check(amount_waived > 0),
 reason text not null check(length(trim(reason)) between 1 and 2000),
 approved_by uuid not null references auth.users(id),
 created_at timestamptz not null default now()
);

create index if not exists property_notes_property_idx on public.property_notes(property_id,created_at desc);
create index if not exists property_documents_property_idx on public.property_documents(property_id,created_at desc);
create index if not exists property_inspections_property_idx on public.property_inspections(property_id,scheduled_at);
create index if not exists property_tax_disputes_status_idx on public.property_tax_disputes(status,created_at desc);

alter table public.property_notes enable row level security;
alter table public.property_documents enable row level security;
alter table public.property_inspections enable row level security;
alter table public.property_tax_disputes enable row level security;
alter table public.property_tax_waivers enable row level security;

drop policy if exists "staff read property notes" on public.property_notes;
create policy "staff read property notes" on public.property_notes for select to authenticated
using(public.current_user_role() in ('admin','agent') and (visibility='staff' or public.current_user_role()='admin' or public.current_staff_role() in ('Head of Real Estate','Senior Estate Agent')));
drop policy if exists "staff add property notes" on public.property_notes;
create policy "staff add property notes" on public.property_notes for insert to authenticated
with check(public.current_user_role() in ('admin','agent') and created_by=auth.uid());
drop policy if exists "staff read property documents" on public.property_documents;
create policy "staff read property documents" on public.property_documents for select to authenticated using(public.current_user_role() in ('admin','agent'));
drop policy if exists "staff add property documents" on public.property_documents;
create policy "staff add property documents" on public.property_documents for insert to authenticated
with check(public.current_user_role() in ('admin','agent') and uploaded_by=auth.uid());
drop policy if exists "staff manage inspections" on public.property_inspections;
create policy "staff manage inspections" on public.property_inspections for all to authenticated
using(public.current_user_role() in ('admin','agent')) with check(public.current_user_role() in ('admin','agent') and created_by=auth.uid());
drop policy if exists "staff read tax disputes" on public.property_tax_disputes;
create policy "staff read tax disputes" on public.property_tax_disputes for select to authenticated using(public.current_user_role() in ('admin','agent'));
drop policy if exists "staff submit tax disputes" on public.property_tax_disputes;
create policy "staff submit tax disputes" on public.property_tax_disputes for insert to authenticated
with check(public.current_user_role() in ('admin','agent') and submitted_by=auth.uid());
drop policy if exists "management read waivers" on public.property_tax_waivers;
drop policy if exists "staff read waivers" on public.property_tax_waivers;
create policy "staff read waivers" on public.property_tax_waivers for select to authenticated
using(public.current_user_role() in ('admin','agent'));

-- Partial payment submissions: payment amounts may be less than the outstanding balance,
-- but may never exceed it. The 2-day cutoff remains in force for non-admin staff.
create or replace function public.submit_property_tax_payment(
 p_obligation_id uuid,p_amount numeric,p_payment_reference text default null
) returns uuid language plpgsql security definer set search_path=public as $$
declare
 v_obligation public.property_tax_obligations%rowtype;
 v_committed numeric(14,2); v_remaining numeric(14,2); v_id uuid;
 v_is_admin boolean;
begin
 if auth.uid() is null or public.current_user_role() not in ('admin','agent') then raise exception 'Staff sign-in required'; end if;
 v_is_admin:=public.current_user_role()='admin';
 if p_amount is null or p_amount<=0 then raise exception 'Payment amount must be greater than zero'; end if;
 select * into v_obligation from public.property_tax_obligations where id=p_obligation_id for update;
 if not found or v_obligation.status in ('paid','waived') then raise exception 'Tax obligation not found or not payable'; end if;
 if not v_is_admin and (now() at time zone 'Africa/Lagos')::date < v_obligation.due_date-2 then
  raise exception 'This tax period cannot be paid until 2 days before its due date. Contact an Admin for an override.';
 end if;
 select coalesce(sum(amount_received),0) into v_committed from public.property_tax_payments
 where obligation_id=p_obligation_id and status in ('approved','pending_approval');
 v_remaining:=round(v_obligation.amount_due-v_committed,2);
 if v_remaining<=0 then raise exception 'This tax obligation has no outstanding balance.'; end if;
 if round(p_amount,2)>v_remaining then raise exception 'Payment exceeds the remaining balance of '||v_remaining::text; end if;
 insert into public.property_tax_payments(obligation_id,amount_received,payment_reference,submitted_by)
 values(p_obligation_id,round(p_amount,2),nullif(trim(coalesce(p_payment_reference,'')),''),auth.uid())
 returning id into v_id;
 update public.property_tax_obligations set status='payment_pending_approval' where id=p_obligation_id;
 insert into public.property_audit_log(actor_user_id,obligation_id,payment_id,action,details)
 values(auth.uid(),p_obligation_id,v_id,'partial_payment_submitted',jsonb_build_object('amount',round(p_amount,2),'remaining_before_submission',v_remaining));
 return v_id;
end; $$;
revoke all on function public.submit_property_tax_payment(uuid,numeric,text) from public,anon;
grant execute on function public.submit_property_tax_payment(uuid,numeric,text) to authenticated;

create or replace function public.admin_waive_property_tax(p_obligation_id uuid,p_amount numeric,p_reason text)
returns void language plpgsql security definer set search_path=public as $$
declare v_o public.property_tax_obligations%rowtype; v_paid numeric(14,2); v_waived numeric(14,2);
begin
 if auth.uid() is null or (public.current_user_role()<>'admin' and public.current_staff_role() not in ('Head of Real Estate','Senior Estate Agent')) then raise exception 'Management approval required'; end if;
 if length(trim(coalesce(p_reason,'')))<5 then raise exception 'Enter a reason of at least 5 characters'; end if;
 select * into v_o from public.property_tax_obligations where id=p_obligation_id for update;
 if not found or v_o.status='paid' then raise exception 'Tax obligation not found or already paid'; end if;
 select coalesce(sum(amount_received),0) into v_paid from public.property_tax_payments where obligation_id=p_obligation_id and status='approved';
 select coalesce(sum(amount_waived),0) into v_waived from public.property_tax_waivers where obligation_id=p_obligation_id;
 if p_amount is null or p_amount<=0 or p_amount>v_o.amount_due-v_paid-v_waived then raise exception 'Waiver must be within the outstanding tax balance'; end if;
 insert into public.property_tax_waivers(obligation_id,amount_waived,reason,approved_by) values(p_obligation_id,p_amount,trim(p_reason),auth.uid());
 if v_paid+v_waived+p_amount>=v_o.amount_due then update public.property_tax_obligations set status='waived' where id=p_obligation_id; end if;
 insert into public.property_audit_log(actor_user_id,obligation_id,action,details) values(auth.uid(),p_obligation_id,'tax_waived',jsonb_build_object('amount',p_amount,'reason',trim(p_reason)));
end; $$;
revoke all on function public.admin_waive_property_tax(uuid,numeric,text) from public,anon;
grant execute on function public.admin_waive_property_tax(uuid,numeric,text) to authenticated;

create or replace function public.admin_transfer_property_owner(
 p_property_id uuid,p_owner_name text,p_owner_number text,p_owner_discord_id text
) returns void language plpgsql security definer set search_path=public as $$
declare v_p public.properties%rowtype;
begin
 if auth.uid() is null or public.current_user_role()<>'admin' then raise exception 'Admin permission required'; end if;
 if length(trim(coalesce(p_owner_name,'')))=0 or length(trim(coalesce(p_owner_number,'')))=0 then raise exception 'Owner name and IC number are required'; end if;
 select * into v_p from public.properties where id=p_property_id for update;
 if not found then raise exception 'Property not found'; end if;
 update public.properties set owner_ic_name=trim(p_owner_name),owner_ic_number=trim(p_owner_number),owner_discord_id=nullif(trim(coalesce(p_owner_discord_id,'')),''),status='active',updated_at=now() where id=p_property_id;
 insert into public.property_audit_log(actor_user_id,property_id,action,details)
 values(auth.uid(),p_property_id,'ownership_transferred',jsonb_build_object('previous_owner',v_p.owner_ic_name,'previous_discord_id',v_p.owner_discord_id,'new_owner',trim(p_owner_name),'new_discord_id',p_owner_discord_id));
end; $$;
revoke all on function public.admin_transfer_property_owner(uuid,text,text,text) from public,anon;
grant execute on function public.admin_transfer_property_owner(uuid,text,text,text) to authenticated;

create or replace function public.admin_review_tax_dispute(p_dispute_id uuid,p_status text,p_resolution text)
returns void language plpgsql security definer set search_path=public as $$
begin
 if auth.uid() is null or (public.current_user_role()<>'admin' and public.current_staff_role() not in ('Head of Real Estate','Senior Estate Agent')) then raise exception 'Management permission required'; end if;
 if p_status not in ('under_review','resolved','rejected') then raise exception 'Invalid dispute status'; end if;
 update public.property_tax_disputes set status=p_status,resolution=nullif(trim(coalesce(p_resolution,'')),''),reviewed_by=auth.uid(),reviewed_at=now() where id=p_dispute_id and status in ('open','under_review');
 if not found then raise exception 'Open dispute not found'; end if;
 insert into public.property_audit_log(actor_user_id,obligation_id,action,details)
 select auth.uid(),obligation_id,'tax_dispute_'||p_status,jsonb_build_object('dispute_id',p_dispute_id,'resolution',p_resolution)
 from public.property_tax_disputes where id=p_dispute_id;
end; $$;
revoke all on function public.admin_review_tax_dispute(uuid,text,text) from public,anon;
grant execute on function public.admin_review_tax_dispute(uuid,text,text) to authenticated;

commit;
