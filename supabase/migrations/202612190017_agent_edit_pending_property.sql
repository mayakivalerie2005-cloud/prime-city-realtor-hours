-- Allow the original submitter to correct their own property registration while pending.
begin;
create or replace function public.agent_edit_pending_property(
 p_property_id uuid, p_property_ref text, p_district smallint, p_address text,
 p_owner_ic_name text, p_owner_ic_number text, p_owner_discord_id text,
 p_purchase_price numeric, p_purchased_on date, p_interior_type text, p_property_type text
) returns jsonb language plpgsql security definer set search_path=public as $$
declare v_updated_id uuid;
begin
 if auth.uid() is null or public.current_user_role() not in ('admin','agent') then raise exception 'Staff sign-in required.'; end if;
 if length(trim(coalesce(p_property_ref,''))) not between 1 and 60 or length(trim(coalesce(p_address,'')))=0
 or length(trim(coalesce(p_owner_ic_name,'')))=0 or length(trim(coalesce(p_owner_ic_number,'')))=0
 or p_district not between 1 and 6 or p_purchase_price is null or p_purchase_price<=0
 or p_purchased_on is null or length(trim(coalesce(p_interior_type,'')))=0
 or p_property_type not in ('normal','family_house','gang_house') then raise exception 'Check all property details and try again.'; end if;
 update public.properties set property_ref=trim(p_property_ref),district=p_district,address=trim(p_address),
 owner_ic_name=trim(p_owner_ic_name),owner_ic_number=trim(p_owner_ic_number),
 owner_discord_id=nullif(trim(coalesce(p_owner_discord_id,'')),''),purchase_price=p_purchase_price,
 purchased_on=p_purchased_on,interior_type=trim(p_interior_type),property_type=p_property_type,updated_at=now()
 where id=p_property_id and submitted_by=auth.uid() and status='pending' returning id into v_updated_id;
 if v_updated_id is null then raise exception 'This property is no longer editable. Only your own pending registrations can be changed.'; end if;
 insert into public.property_audit_log(actor_user_id,property_id,action,details)
 values(auth.uid(),v_updated_id,'pending_property_edited',jsonb_build_object('property_ref',trim(p_property_ref)));
 return jsonb_build_object('success',true,'property_id',v_updated_id);
end; $$;
revoke all on function public.agent_edit_pending_property(uuid,text,smallint,text,text,text,text,numeric,date,text,text) from public;
grant execute on function public.agent_edit_pending_property(uuid,text,smallint,text,text,text,text,numeric,date,text,text) to authenticated;
commit;