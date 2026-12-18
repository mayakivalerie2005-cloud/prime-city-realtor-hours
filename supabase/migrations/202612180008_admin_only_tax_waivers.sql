-- Ensure waiver retraction fields and staff-name lookup exist even on older installations.
alter table public.property_tax_waivers
  add column if not exists retracted_at timestamptz,
  add column if not exists retracted_by uuid references auth.users(id),
  add column if not exists retraction_reason text;

create or replace function public.get_property_audit_actor_names(p_user_ids uuid[])
returns table(user_id uuid, display_name text)
language sql stable security definer set search_path=public as $$
 select p.user_id,
        coalesce(nullif(trim(a.name),''),case when p.role='admin' then 'Administrator' else 'Staff member' end)
 from public.profiles p
 left join public.agents a on a.id=p.agent_id
 where p.user_id=any(coalesce(p_user_ids,'{}'::uuid[]))
   and public.current_user_role() in ('admin','agent');
$$;
revoke all on function public.get_property_audit_actor_names(uuid[]) from public,anon;
grant execute on function public.get_property_audit_actor_names(uuid[]) to authenticated;

-- PRIME CITY: all tax waivers require Administrator approval.
create table if not exists public.property_tax_waiver_requests (
  id uuid primary key default gen_random_uuid(),
  obligation_id uuid not null references public.property_tax_obligations(id),
  amount_requested numeric(14,2) not null check(amount_requested>0),
  reason text not null check(length(trim(reason)) between 5 and 2000),
  requested_by uuid not null references auth.users(id),
  status text not null default 'pending' check(status in ('pending','approved','rejected')),
  reviewed_by uuid references auth.users(id),
  reviewed_at timestamptz,
  review_reason text,
  created_at timestamptz not null default now()
);

alter table public.property_tax_waiver_requests enable row level security;
grant select on public.property_tax_waiver_requests to authenticated;
drop policy if exists "staff read waiver requests" on public.property_tax_waiver_requests;
create policy "staff read waiver requests"
 on public.property_tax_waiver_requests for select to authenticated
 using(public.current_user_role() in ('admin','agent'));

create or replace function public.submit_property_tax_waiver_request(
 p_obligation_id uuid,p_amount numeric,p_reason text
) returns uuid
language plpgsql security definer set search_path=public as $$
declare v_o public.property_tax_obligations%rowtype; v_paid numeric(14,2); v_waived numeric(14,2); v_id uuid;
begin
 if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
   raise exception 'Staff sign-in required';
 end if;
 if length(trim(coalesce(p_reason,'')))<5 then
   raise exception 'Enter a reason of at least 5 characters';
 end if;
 select * into v_o from public.property_tax_obligations where id=p_obligation_id for update;
 if not found or v_o.status='paid' then raise exception 'Tax obligation not found or already paid'; end if;
 select coalesce(sum(amount_received),0) into v_paid from public.property_tax_payments
  where obligation_id=p_obligation_id and status='approved';
 select coalesce(sum(amount_waived),0) into v_waived from public.property_tax_waivers
  where obligation_id=p_obligation_id and retracted_at is null;
 if p_amount is null or p_amount<=0 or p_amount>v_o.amount_due-v_paid-v_waived then
   raise exception 'Requested waiver must be within the outstanding tax balance';
 end if;
 insert into public.property_tax_waiver_requests(obligation_id,amount_requested,reason,requested_by)
 values(p_obligation_id,p_amount,trim(p_reason),auth.uid()) returning id into v_id;
 insert into public.property_audit_log(actor_user_id,obligation_id,action,details)
 values(auth.uid(),p_obligation_id,'tax_waiver_requested',jsonb_build_object('request_id',v_id,'amount',p_amount,'reason',trim(p_reason)));
 return v_id;
end;
$$;

create or replace function public.admin_review_property_tax_waiver_request(
 p_request_id uuid,p_approve boolean,p_review_reason text default ''
) returns void
language plpgsql security definer set search_path=public as $$
declare v_r public.property_tax_waiver_requests%rowtype; v_o public.property_tax_obligations%rowtype;
 v_paid numeric(14,2); v_waived numeric(14,2);
begin
 if auth.uid() is null or public.current_user_role()<>'admin' then
   raise exception 'Administrator access required to approve or reject tax waivers';
 end if;
 if not p_approve and length(trim(coalesce(p_review_reason,'')))<5 then
   raise exception 'Enter a rejection reason of at least 5 characters';
 end if;
 select * into v_r from public.property_tax_waiver_requests where id=p_request_id for update;
 if not found or v_r.status<>'pending' then raise exception 'Pending waiver request not found'; end if;
 select * into v_o from public.property_tax_obligations where id=v_r.obligation_id for update;
 if not found then raise exception 'Tax obligation not found'; end if;

 if p_approve then
   if v_o.status='paid' then raise exception 'This tax obligation is already paid'; end if;
   select coalesce(sum(amount_received),0) into v_paid from public.property_tax_payments
    where obligation_id=v_r.obligation_id and status='approved';
   select coalesce(sum(amount_waived),0) into v_waived from public.property_tax_waivers
    where obligation_id=v_r.obligation_id and retracted_at is null;
   if v_r.amount_requested>v_o.amount_due-v_paid-v_waived then
     raise exception 'The outstanding balance has changed; the requested waiver exceeds it';
   end if;
   insert into public.property_tax_waivers(obligation_id,amount_waived,reason,approved_by)
   values(v_r.obligation_id,v_r.amount_requested,v_r.reason,auth.uid());
   if v_paid+v_waived+v_r.amount_requested>=v_o.amount_due then
     update public.property_tax_obligations set status='waived' where id=v_r.obligation_id;
   end if;
 end if;

 update public.property_tax_waiver_requests
 set status=case when p_approve then 'approved' else 'rejected' end,
     reviewed_by=auth.uid(),reviewed_at=now(),review_reason=nullif(trim(coalesce(p_review_reason,'')),'')
 where id=p_request_id;

 insert into public.property_audit_log(actor_user_id,obligation_id,action,details)
 values(auth.uid(),v_r.obligation_id,
   case when p_approve then 'tax_waiver_request_approved' else 'tax_waiver_request_rejected' end,
   jsonb_build_object('request_id',v_r.id,'amount',v_r.amount_requested,'request_reason',v_r.reason,'review_reason',trim(coalesce(p_review_reason,''))));
end;
$$;

-- Enforce Administrator-only approval at database level, regardless of portal UI.
create or replace function public.admin_waive_property_tax(p_obligation_id uuid,p_amount numeric,p_reason text)
returns void language plpgsql security definer set search_path=public as $$
declare v_o public.property_tax_obligations%rowtype; v_paid numeric(14,2); v_waived numeric(14,2);
begin
 if auth.uid() is null or public.current_user_role()<>'admin' then
   raise exception 'Administrator access required to authorise tax waivers';
 end if;
 if length(trim(coalesce(p_reason,'')))<5 then raise exception 'Enter a reason of at least 5 characters'; end if;
 select * into v_o from public.property_tax_obligations where id=p_obligation_id for update;
 if not found or v_o.status='paid' then raise exception 'Tax obligation not found or already paid'; end if;
 select coalesce(sum(amount_received),0) into v_paid from public.property_tax_payments
  where obligation_id=p_obligation_id and status='approved';
 select coalesce(sum(amount_waived),0) into v_waived from public.property_tax_waivers
  where obligation_id=p_obligation_id and retracted_at is null;
 if p_amount is null or p_amount<=0 or p_amount>v_o.amount_due-v_paid-v_waived then
   raise exception 'Waiver must be within the outstanding tax balance';
 end if;
 insert into public.property_tax_waivers(obligation_id,amount_waived,reason,approved_by)
 values(p_obligation_id,p_amount,trim(p_reason),auth.uid());
 if v_paid+v_waived+p_amount>=v_o.amount_due then
   update public.property_tax_obligations set status='waived' where id=p_obligation_id;
 end if;
 insert into public.property_audit_log(actor_user_id,obligation_id,action,details)
 values(auth.uid(),p_obligation_id,'tax_waived',jsonb_build_object('amount',p_amount,'reason',trim(p_reason)));
end;
$$;

-- Only Administrators may retract a processed waiver.
create or replace function public.admin_retract_property_tax_waiver(p_waiver_id uuid,p_reason text)
returns void language plpgsql security definer set search_path=public as $$
declare v_w public.property_tax_waivers%rowtype; v_o public.property_tax_obligations%rowtype;
 v_paid numeric(14,2); v_active_waived numeric(14,2); v_remaining numeric(14,2);
begin
 if auth.uid() is null or public.current_user_role()<>'admin' then
   raise exception 'Administrator access required to retract tax waivers';
 end if;
 if length(trim(coalesce(p_reason,'')))<5 then raise exception 'Enter a retraction reason of at least 5 characters'; end if;
 select * into v_w from public.property_tax_waivers where id=p_waiver_id for update;
 if not found then raise exception 'Waiver record not found'; end if;
 if v_w.retracted_at is not null then raise exception 'This waiver has already been retracted'; end if;
 select * into v_o from public.property_tax_obligations where id=v_w.obligation_id for update;
 if not found then raise exception 'Tax obligation not found'; end if;
 select coalesce(sum(amount_received),0) into v_paid from public.property_tax_payments
  where obligation_id=v_w.obligation_id and status='approved';
 select coalesce(sum(amount_waived),0) into v_active_waived from public.property_tax_waivers
  where obligation_id=v_w.obligation_id and retracted_at is null and id<>v_w.id;
 update public.property_tax_waivers set retracted_at=now(),retracted_by=auth.uid(),retraction_reason=trim(p_reason)
  where id=p_waiver_id;
 v_remaining:=greatest(0,round(v_o.amount_due-v_paid-v_active_waived,2));
 update public.property_tax_obligations set status=case
  when v_remaining<=0 then case when v_paid>=v_o.amount_due then 'paid' else 'waived' end
  when v_o.due_date<current_date then 'overdue' else 'due' end
  where id=v_w.obligation_id;
 insert into public.property_audit_log(actor_user_id,obligation_id,action,details)
 values(auth.uid(),v_w.obligation_id,'tax_waiver_retracted',
 jsonb_build_object('waiver_id',v_w.id,'amount',v_w.amount_waived,'original_reason',v_w.reason,'retraction_reason',trim(p_reason)));
end;
$$;

revoke all on function public.submit_property_tax_waiver_request(uuid,numeric,text) from public,anon;
grant execute on function public.submit_property_tax_waiver_request(uuid,numeric,text) to authenticated;
revoke all on function public.admin_review_property_tax_waiver_request(uuid,boolean,text) from public,anon;
grant execute on function public.admin_review_property_tax_waiver_request(uuid,boolean,text) to authenticated;
revoke all on function public.admin_waive_property_tax(uuid,numeric,text) from public,anon;
grant execute on function public.admin_waive_property_tax(uuid,numeric,text) to authenticated;
revoke all on function public.admin_retract_property_tax_waiver(uuid,text) from public,anon;
grant execute on function public.admin_retract_property_tax_waiver(uuid,text) to authenticated;
