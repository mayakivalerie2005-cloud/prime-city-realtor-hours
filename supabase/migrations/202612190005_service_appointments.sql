-- PRIME CITY: expand appointments into a service-wide booking register.
begin;

alter table public.property_appointments
  add column if not exists service_type text not null default 'general_consultation';

alter table public.property_appointments
  drop constraint if exists property_appointments_check;

alter table public.property_appointments
  add constraint property_appointments_property_or_service_check
  check (
    property_id is not null
    or obligation_id is null
  );

alter table public.property_appointments
  add constraint property_appointments_service_type_check
  check (service_type in (
    'property_purchase',
    'property_viewing',
    'property_enquiry',
    'interior_consultation',
    'ownership_transfer',
    'property_tax',
    'homeowner_support',
    'general_consultation'
  ));

create or replace function public.create_property_appointment(
  p_service_type text,
  p_property_id uuid,
  p_obligation_id uuid,
  p_customer_name text,
  p_customer_discord_id text,
  p_scheduled_at timestamptz,
  p_discord_ticket_id text default null
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_property public.properties%rowtype;
  v_due_date date;
  v_id uuid;
  v_customer_name text;
  v_customer_discord_id text;
begin
  if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
    raise exception 'Staff sign-in required';
  end if;

  if p_service_type not in (
    'property_purchase','property_viewing','property_enquiry',
    'interior_consultation','ownership_transfer','property_tax',
    'homeowner_support','general_consultation'
  ) then
    raise exception 'Choose a valid appointment service';
  end if;

  if p_scheduled_at is null or p_scheduled_at <= now() then
    raise exception 'Choose an appointment time in the future';
  end if;

  if nullif(trim(coalesce(p_customer_name,'')),'') is null then
    raise exception 'Enter the customer name';
  end if;

  if p_obligation_id is not null and p_property_id is null then
    select p.* into v_property
    from public.properties p
    join public.property_tax_obligations o on o.property_id=p.id
    where o.id=p_obligation_id and p.status='active';
    if not found then raise exception 'Active property or tax obligation not found'; end if;
    v_due_date := (select due_date from public.property_tax_obligations where id=p_obligation_id);
    p_property_id := v_property.id;
  elsif p_property_id is not null then
    select * into v_property from public.properties where id=p_property_id and status='active';
    if not found then raise exception 'Active property not found'; end if;
    if p_obligation_id is not null then
      select due_date into v_due_date
      from public.property_tax_obligations
      where id=p_obligation_id and property_id=p_property_id;
      if v_due_date is null then raise exception 'Tax obligation does not belong to this property'; end if;
    end if;
  elsif p_obligation_id is not null then
    raise exception 'Select the property linked to this tax obligation';
  end if;

  if v_due_date is not null and (now() at time zone 'Africa/Lagos')::date > v_due_date - 2 then
    raise exception 'Tax appointments must be booked at least 2 days before the due date';
  end if;

  v_customer_name := trim(p_customer_name);
  v_customer_discord_id := nullif(trim(coalesce(p_customer_discord_id,'')),'');

  insert into public.property_appointments(
    property_id,obligation_id,owner_name,owner_discord_id,scheduled_at,
    assigned_agent_id,status,discord_ticket_id,created_by,service_type
  ) values (
    p_property_id,p_obligation_id,v_customer_name,v_customer_discord_id,p_scheduled_at,
    case when p_property_id is not null then v_property.assigned_agent_id else null end,
    'requested',nullif(trim(coalesce(p_discord_ticket_id,'')),''),auth.uid(),p_service_type
  ) returning id into v_id;

  insert into public.property_audit_log(actor_user_id,property_id,obligation_id,action,details)
  values(auth.uid(),p_property_id,p_obligation_id,'service_appointment_created',
    jsonb_build_object('appointment_id',v_id,'service_type',p_service_type,
      'customer_name',v_customer_name,'scheduled_at',p_scheduled_at,
      'discord_ticket_id',p_discord_ticket_id));

  return v_id;
end;
$$;

revoke all on function public.create_property_appointment(text,uuid,uuid,text,text,timestamptz,text) from public,anon;
grant execute on function public.create_property_appointment(text,uuid,uuid,text,text,timestamptz,text) to authenticated;

commit;
