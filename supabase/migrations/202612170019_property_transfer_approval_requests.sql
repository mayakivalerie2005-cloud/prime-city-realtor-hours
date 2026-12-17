-- PRIME CITY: Staff property transfer requests with management approval.
begin;

create table if not exists public.property_transfer_requests (
 id uuid primary key default gen_random_uuid(),
 property_id uuid not null references public.properties(id) on delete cascade,
 requested_by uuid not null references auth.users(id),
 new_owner_name text not null check(length(trim(new_owner_name)) between 1 and 120),
 new_owner_number text not null check(length(trim(new_owner_number)) between 1 and 80),
 new_owner_discord_id text,
 status text not null default 'pending' check(status in ('pending','approved','rejected')),
 reviewed_by uuid references auth.users(id),
 reviewed_at timestamptz,
 review_reason text,
 created_at timestamptz not null default now()
);

create index if not exists property_transfer_requests_status_idx
 on public.property_transfer_requests(status,created_at desc);
create unique index if not exists one_pending_transfer_per_property
 on public.property_transfer_requests(property_id) where status='pending';

alter table public.property_transfer_requests enable row level security;

drop policy if exists "staff read property transfer requests" on public.property_transfer_requests;
create policy "staff read property transfer requests"
 on public.property_transfer_requests for select to authenticated
 using(public.current_user_role() in ('admin','agent'));

drop policy if exists "staff submit property transfer requests" on public.property_transfer_requests;
create policy "staff submit property transfer requests"
 on public.property_transfer_requests for insert to authenticated
 with check(public.current_user_role() in ('admin','agent') and requested_by=auth.uid());

grant select,insert on public.property_transfer_requests to authenticated;

create or replace function public.submit_property_transfer_request(
 p_property_id uuid,
 p_new_owner_name text,
 p_new_owner_number text,
 p_new_owner_discord_id text default null
) returns uuid
language plpgsql security definer set search_path=public as $$
declare
 v_property public.properties%rowtype;
 v_id uuid;
begin
 if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
  raise exception 'Staff sign-in required';
 end if;
 if length(trim(coalesce(p_new_owner_name,'')))=0 or length(trim(coalesce(p_new_owner_number,'')))=0 then
  raise exception 'New owner name and IC number are required';
 end if;
 select * into v_property from public.properties where id=p_property_id for update;
 if not found or v_property.status<>'active' then
  raise exception 'Only active properties can be transferred';
 end if;
 if v_property.owner_ic_name=trim(p_new_owner_name)
    and v_property.owner_ic_number=trim(p_new_owner_number) then
  raise exception 'The new owner details match the current owner';
 end if;
 insert into public.property_transfer_requests
  (property_id,requested_by,new_owner_name,new_owner_number,new_owner_discord_id)
 values
  (p_property_id,auth.uid(),trim(p_new_owner_name),trim(p_new_owner_number),
   nullif(trim(coalesce(p_new_owner_discord_id,'')),''))
 returning id into v_id;
 insert into public.property_audit_log(actor_user_id,property_id,action,details)
 values(auth.uid(),p_property_id,'ownership_transfer_requested',
  jsonb_build_object('request_id',v_id,'new_owner',trim(p_new_owner_name)));
 return v_id;
end;
$$;

create or replace function public.review_property_transfer_request(
 p_request_id uuid,
 p_approve boolean,
 p_reason text default null
) returns void
language plpgsql security definer set search_path=public as $$
declare
 v_request public.property_transfer_requests%rowtype;
 v_property public.properties%rowtype;
 v_is_admin boolean := public.current_user_role()='admin';
begin
 if auth.uid() is null or (
  not v_is_admin and public.current_staff_role() not in ('Head of Real Estate','Senior Estate Agent')
 ) then
  raise exception 'Admin, Head of Real Estate or Senior Estate Agent permission required';
 end if;

 select * into v_request from public.property_transfer_requests
 where id=p_request_id for update;
 if not found or v_request.status<>'pending' then
  raise exception 'Transfer request is no longer pending';
 end if;
 if v_request.requested_by=auth.uid() then
  raise exception 'You cannot approve your own transfer request';
 end if;

 select * into v_property from public.properties
 where id=v_request.property_id for update;
 if not found or v_property.status<>'active' then
  raise exception 'Property is no longer active';
 end if;

 if p_approve then
  update public.properties
  set owner_ic_name=v_request.new_owner_name,
      owner_ic_number=v_request.new_owner_number,
      owner_discord_id=v_request.new_owner_discord_id,
      updated_at=now()
  where id=v_request.property_id;
  update public.property_transfer_requests
  set status='approved',reviewed_by=auth.uid(),reviewed_at=now(),
      review_reason=nullif(trim(coalesce(p_reason,'')),'')
  where id=p_request_id;
 else
  if length(trim(coalesce(p_reason,'')))<3 then
   raise exception 'Enter a reason of at least 3 characters';
  end if;
  update public.property_transfer_requests
  set status='rejected',reviewed_by=auth.uid(),reviewed_at=now(),
      review_reason=trim(p_reason)
  where id=p_request_id;
 end if;

 insert into public.property_audit_log(actor_user_id,property_id,action,details)
 values(auth.uid(),v_request.property_id,
  case when p_approve then 'ownership_transfer_approved' else 'ownership_transfer_rejected' end,
  jsonb_build_object('request_id',p_request_id,
   'previous_owner',v_property.owner_ic_name,
   'new_owner',v_request.new_owner_name,
   'reason',nullif(trim(coalesce(p_reason,'')),'')));
end;
$$;

revoke all on function public.submit_property_transfer_request(uuid,text,text,text) from public,anon;
revoke all on function public.review_property_transfer_request(uuid,boolean,text) from public,anon;
grant execute on function public.submit_property_transfer_request(uuid,text,text,text) to authenticated;
grant execute on function public.review_property_transfer_request(uuid,boolean,text) to authenticated;

commit;