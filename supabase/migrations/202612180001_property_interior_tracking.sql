-- PRIME CITY: interior selection and per-owner interior change tracking.
begin;
alter table public.properties add column if not exists interior_type text not null default 'Not recorded';
create table if not exists public.property_interior_changes (
 id uuid primary key default gen_random_uuid(),
 property_id uuid not null references public.properties(id) on delete cascade,
 owner_ic_number text not null,
 previous_interior_type text not null,
 new_interior_type text not null,
 reason text not null,
 changed_by uuid not null references auth.users(id),
 changed_at timestamptz not null default now(),
 check (length(trim(new_interior_type)) between 1 and 120),
 check (length(trim(reason)) >= 5)
);
create index if not exists property_interior_changes_property_owner_idx
 on public.property_interior_changes(property_id,owner_ic_number,changed_at desc);
alter table public.property_interior_changes enable row level security;
drop policy if exists "staff read interior changes" on public.property_interior_changes;
create policy "staff read interior changes" on public.property_interior_changes
 for select to authenticated using (public.current_user_role() in ('admin','agent'));

drop function if exists public.submit_property(text,smallint,text,text,text,text,numeric,date);
create function public.submit_property(
 p_property_ref text,p_district smallint,p_address text,p_owner_ic_name text,
 p_owner_ic_number text,p_owner_discord_id text,p_purchase_price numeric,
 p_purchased_on date,p_interior_type text
) returns uuid language plpgsql security definer set search_path=public as $$
declare v_id uuid;
begin
 if auth.uid() is null or public.current_user_role() not in ('admin','agent') then raise exception 'Staff sign-in required'; end if;
 if length(trim(coalesce(p_property_ref,'')))=0 or length(trim(coalesce(p_address,'')))=0
 or length(trim(coalesce(p_owner_ic_name,'')))=0 or length(trim(coalesce(p_owner_ic_number,'')))=0
 or length(trim(coalesce(p_interior_type,'')))=0 or length(trim(p_interior_type))>120
 or p_district not between 1 and 6 or p_purchase_price is null or p_purchase_price<=0 or p_purchased_on is null
 then raise exception 'Complete all required property details, including interior type'; end if;
 insert into public.properties(property_ref,district,address,owner_ic_name,owner_ic_number,owner_discord_id,purchase_price,purchased_on,interior_type,submitted_by)
 values(trim(p_property_ref),p_district,trim(p_address),trim(p_owner_ic_name),trim(p_owner_ic_number),
 nullif(trim(coalesce(p_owner_discord_id,'')),''),p_purchase_price,p_purchased_on,trim(p_interior_type),auth.uid())
 returning id into v_id;
 insert into public.property_audit_log(actor_user_id,property_id,action,details)
 values(auth.uid(),v_id,'property_submitted',jsonb_build_object('property_ref',p_property_ref,'interior_type',trim(p_interior_type)));
 return v_id;
end $$;

create or replace function public.record_property_interior_change(p_property_id uuid,p_new_interior_type text,p_reason text)
returns integer language plpgsql security definer set search_path=public as $$
declare v_property public.properties%rowtype; v_used integer;
begin
 if auth.uid() is null or not (public.current_user_role()='admin'
 or public.current_staff_role() in ('Head of Real Estate','Senior Estate Agent')) then
 raise exception 'Only Admin, Head of Real Estate or Senior Estate Agent can approve interior changes'; end if;
 if length(trim(coalesce(p_new_interior_type,'')))=0 or length(trim(p_new_interior_type))>120 then
 raise exception 'Enter a valid interior type (maximum 120 characters)'; end if;
 if length(trim(coalesce(p_reason,'')))<5 then raise exception 'Provide a reason of at least 5 characters'; end if;
 select * into v_property from public.properties where id=p_property_id for update;
 if not found or v_property.status<>'active' then raise exception 'Only active registered properties can have interior changes'; end if;
 select count(*) into v_used from public.property_interior_changes
 where property_id=p_property_id and owner_ic_number=v_property.owner_ic_number;
 if v_used>=2 then raise exception 'This owner has already used both interior changes for this property'; end if;
 insert into public.property_interior_changes(property_id,owner_ic_number,previous_interior_type,new_interior_type,reason,changed_by)
 values(p_property_id,v_property.owner_ic_number,v_property.interior_type,trim(p_new_interior_type),trim(p_reason),auth.uid());
 update public.properties set interior_type=trim(p_new_interior_type),updated_at=now() where id=p_property_id;
 insert into public.property_audit_log(actor_user_id,property_id,action,details)
 values(auth.uid(),p_property_id,'property_interior_changed',jsonb_build_object('owner_ic_number',v_property.owner_ic_number,
 'previous_interior_type',v_property.interior_type,'new_interior_type',trim(p_new_interior_type),
 'reason',trim(p_reason),'change_number',v_used+1));
 return v_used+1;
end $$;
revoke all on function public.submit_property(text,smallint,text,text,text,text,numeric,date,text) from public,anon;
grant execute on function public.submit_property(text,smallint,text,text,text,text,numeric,date,text) to authenticated;
revoke all on function public.record_property_interior_change(uuid,text,text) from public,anon;
grant execute on function public.record_property_interior_change(uuid,text,text) to authenticated;
commit;
