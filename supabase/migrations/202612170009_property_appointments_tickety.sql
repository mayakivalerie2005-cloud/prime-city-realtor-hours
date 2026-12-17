-- PRIME CITY Property & Tax: appointment booking and Tickety claim linking.
begin;

alter table public.property_appointments
  add column if not exists claimed_by_discord_id text,
  add column if not exists tickety_claimed_at timestamptz;

create index if not exists property_appointments_ticket_idx
  on public.property_appointments(discord_ticket_id)
  where discord_ticket_id is not null;

create or replace function public.create_property_appointment(
  p_property_id uuid,
  p_obligation_id uuid,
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
begin
  if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
    raise exception 'Staff sign-in required';
  end if;
  if p_scheduled_at is null or p_scheduled_at <= now() then
    raise exception 'Choose an appointment time in the future';
  end if;

  if p_property_id is null and p_obligation_id is null then
    raise exception 'Choose a property or tax obligation';
  end if;

  if p_property_id is null then
    select p.* into v_property
    from public.properties p
    join public.property_tax_obligations o on o.property_id=p.id
    where o.id=p_obligation_id;
    select due_date into v_due_date from public.property_tax_obligations where id=p_obligation_id;
  else
    select * into v_property from public.properties where id=p_property_id;
    if p_obligation_id is not null then
      select due_date into v_due_date from public.property_tax_obligations
      where id=p_obligation_id and property_id=p_property_id;
      if v_due_date is null then raise exception 'Tax obligation does not belong to this property'; end if;
    end if;
  end if;

  if not found or v_property.id is null or v_property.status <> 'active' then
    raise exception 'Active property not found';
  end if;

  -- The appointment request must be made at least two days before the linked tax due date.
  if v_due_date is not null and (now() at time zone 'Africa/Lagos')::date > v_due_date - 2 then
    raise exception 'Tax appointments must be booked at least 2 days before the due date';
  end if;

  insert into public.property_appointments(
    property_id,obligation_id,owner_name,owner_discord_id,scheduled_at,
    assigned_agent_id,status,discord_ticket_id,created_by
  ) values (
    v_property.id,p_obligation_id,v_property.owner_ic_name,v_property.owner_discord_id,
    p_scheduled_at,v_property.assigned_agent_id,
    case when nullif(trim(coalesce(p_discord_ticket_id,'')),'') is null then 'requested' else 'requested' end,
    nullif(trim(coalesce(p_discord_ticket_id,'')),''),auth.uid()
  ) returning id into v_id;

  insert into public.property_audit_log(actor_user_id,property_id,obligation_id,action,details)
  values(auth.uid(),v_property.id,p_obligation_id,'appointment_requested',
    jsonb_build_object('appointment_id',v_id,'scheduled_at',p_scheduled_at,'discord_ticket_id',p_discord_ticket_id));

  return v_id;
end;
$$;

-- Tickety claims only confirm the appointment and attach the original claimant.
-- A ticket close never approves a property or tax payment.
create or replace function public.process_property_tickety_claim(
  p_ticket_id text,
  p_claimed_by_discord_id text
) returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_agent_id uuid;
  v_count integer := 0;
begin
  if p_ticket_id is null or trim(p_ticket_id)='' or
     p_claimed_by_discord_id is null or trim(p_claimed_by_discord_id)='' then
    return 0;
  end if;

  select id into v_agent_id
  from public.agents
  where discord_user_id=trim(p_claimed_by_discord_id) and active=true
  limit 1;

  if v_agent_id is null then return 0; end if;

  update public.property_appointments
  set assigned_agent_id=v_agent_id,
      claimed_by_discord_id=trim(p_claimed_by_discord_id),
      tickety_claimed_at=now(),
      status='confirmed'
  where discord_ticket_id=trim(p_ticket_id)
    and status in ('requested','booked')
    and (assigned_agent_id is null or assigned_agent_id=v_agent_id);

  get diagnostics v_count = row_count;

  if v_count > 0 then
    insert into public.property_audit_log(actor_user_id,property_id,obligation_id,action,details)
    select null,pa.property_id,pa.obligation_id,'appointment_tickety_claimed',
      jsonb_build_object('ticket_id',p_ticket_id,'claimed_by_discord_id',p_claimed_by_discord_id,'agent_id',v_agent_id)
    from public.property_appointments pa
    where pa.discord_ticket_id=trim(p_ticket_id)
      and pa.claimed_by_discord_id=trim(p_claimed_by_discord_id);
  end if;

  return v_count;
end;
$$;

revoke all on function public.create_property_appointment(uuid,uuid,timestamptz,text) from public;
grant execute on function public.create_property_appointment(uuid,uuid,timestamptz,text) to authenticated;
revoke all on function public.process_property_tickety_claim(text,text) from public,anon,authenticated;
grant execute on function public.process_property_tickety_claim(text,text) to service_role;

commit;
