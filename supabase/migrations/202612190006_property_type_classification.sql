-- PRIME CITY: classify registered properties.
begin;

alter table public.properties
  add column if not exists property_type text not null default 'normal';

alter table public.properties
  drop constraint if exists properties_property_type_check;

alter table public.properties
  add constraint properties_property_type_check
  check (property_type in ('normal','family_house','gang_house'));

create or replace function public.submit_property(
  p_property_ref text,
  p_district smallint,
  p_address text,
  p_owner_ic_name text,
  p_owner_ic_number text,
  p_owner_discord_id text,
  p_purchase_price numeric,
  p_purchased_on date,
  p_interior_type text,
  p_property_type text default 'normal'
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
  v_property_type text := coalesce(nullif(trim(p_property_type),''),'normal');
begin
  if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
    raise exception 'Staff sign-in required';
  end if;

  if length(trim(coalesce(p_property_ref,'')))=0
     or length(trim(coalesce(p_address,'')))=0
     or length(trim(coalesce(p_owner_ic_name,'')))=0
     or length(trim(coalesce(p_owner_ic_number,'')))=0
     or length(trim(coalesce(p_interior_type,'')))=0
     or p_district not between 1 and 6
     or p_purchase_price is null or p_purchase_price<=0
     or p_purchased_on is null then
    raise exception 'Complete all required property details';
  end if;

  if v_property_type not in ('normal','family_house','gang_house') then
    raise exception 'Choose a valid property type';
  end if;

  insert into public.properties(
    property_ref,district,address,owner_ic_name,owner_ic_number,
    owner_discord_id,purchase_price,purchased_on,interior_type,
    property_type,submitted_by
  ) values (
    trim(p_property_ref),p_district,trim(p_address),trim(p_owner_ic_name),
    trim(p_owner_ic_number),nullif(trim(coalesce(p_owner_discord_id,'')),''),
    p_purchase_price,p_purchased_on,trim(p_interior_type),
    v_property_type,auth.uid()
  ) returning id into v_id;

  insert into public.property_audit_log(actor_user_id,property_id,action,details)
  values(auth.uid(),v_id,'property_submitted',
    jsonb_build_object('property_ref',p_property_ref,'property_type',v_property_type));

  return v_id;
end;
$$;

revoke all on function public.submit_property(text,smallint,text,text,text,text,numeric,date,text,text) from public,anon;
grant execute on function public.submit_property(text,smallint,text,text,text,text,numeric,date,text,text) to authenticated;

commit;
