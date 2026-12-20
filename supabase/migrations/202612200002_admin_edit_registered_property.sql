-- Admin-only editing of active registered properties.
-- Existing tax obligations, payments, waivers and notifications are intentionally untouched.
begin;

create or replace function public.admin_edit_registered_property(
 p_property_id uuid,
 p_property_ref text,
 p_district smallint,
 p_address text,
 p_owner_ic_name text,
 p_owner_ic_number text,
 p_owner_discord_id text,
 p_purchase_price numeric,
 p_purchased_on date,
 p_interior_type text,
 p_property_type text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
 v_before public.properties%rowtype;
 v_after public.properties%rowtype;
begin
 if auth.uid() is null or public.current_user_role() <> 'admin' then
   raise exception 'Only administrators can edit registered properties';
 end if;

 if length(trim(coalesce(p_property_ref,''))) not between 1 and 60
    or length(trim(coalesce(p_address,''))) = 0
    or length(trim(coalesce(p_owner_ic_name,''))) = 0
    or length(trim(coalesce(p_owner_ic_number,''))) = 0
    or length(trim(coalesce(p_interior_type,''))) not between 1 and 120
    or p_district not between 1 and 6
    or p_purchase_price is null or p_purchase_price <= 0
    or p_purchased_on is null
    or p_property_type not in ('normal','family_house','gang_house') then
   raise exception 'Check all property details and try again';
 end if;

 select * into v_before
 from public.properties
 where id = p_property_id
 for update;

 if not found or v_before.status <> 'active' then
   raise exception 'Only active registered properties can be edited';
 end if;

 update public.properties
 set property_ref = trim(p_property_ref),
     district = p_district,
     address = trim(p_address),
     owner_ic_name = trim(p_owner_ic_name),
     owner_ic_number = trim(p_owner_ic_number),
     owner_discord_id = nullif(trim(coalesce(p_owner_discord_id,'')), ''),
     purchase_price = p_purchase_price,
     purchased_on = p_purchased_on,
     interior_type = trim(p_interior_type),
     property_type = p_property_type,
     updated_at = now()
 where id = p_property_id
 returning * into v_after;

 insert into public.property_audit_log(actor_user_id, property_id, action, details)
 values (
   auth.uid(),
   p_property_id,
   'registered_property_admin_edited',
   jsonb_build_object(
     'before', jsonb_build_object(
       'property_ref', v_before.property_ref,
       'district', v_before.district,
       'address', v_before.address,
       'owner_ic_name', v_before.owner_ic_name,
       'owner_ic_number', v_before.owner_ic_number,
       'owner_discord_id', v_before.owner_discord_id,
       'purchase_price', v_before.purchase_price,
       'purchased_on', v_before.purchased_on,
       'interior_type', v_before.interior_type,
       'property_type', v_before.property_type
     ),
     'after', jsonb_build_object(
       'property_ref', v_after.property_ref,
       'district', v_after.district,
       'address', v_after.address,
       'owner_ic_name', v_after.owner_ic_name,
       'owner_ic_number', v_after.owner_ic_number,
       'owner_discord_id', v_after.owner_discord_id,
       'purchase_price', v_after.purchase_price,
       'purchased_on', v_after.purchased_on,
       'interior_type', v_after.interior_type,
       'property_type', v_after.property_type
     ),
     'tax_history_preserved', true
   )
 );

 return jsonb_build_object('success', true, 'property_id', p_property_id);
end;
$$;

revoke all on function public.admin_edit_registered_property(uuid,text,smallint,text,text,text,text,numeric,date,text,text)
from public, anon;

grant execute on function public.admin_edit_registered_property(uuid,text,smallint,text,text,text,text,numeric,date,text,text)
to authenticated;

commit;
