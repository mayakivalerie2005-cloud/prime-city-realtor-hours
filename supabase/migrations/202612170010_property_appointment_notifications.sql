-- PRIME CITY: appointment status control and booking confirmation DMs.
begin;

create or replace function public.update_property_appointment_status(
  p_appointment_id uuid,
  p_status text
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_appointment public.property_appointments%rowtype;
begin
  if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
    raise exception 'Staff sign-in required';
  end if;
  if p_status not in ('booked','completed','cancelled','missed') then
    raise exception 'Invalid appointment status';
  end if;

  select * into v_appointment
  from public.property_appointments
  where id=p_appointment_id
  for update;

  if not found then raise exception 'Appointment not found'; end if;
  if v_appointment.status='cancelled' then raise exception 'Cancelled appointments cannot be reopened'; end if;

  update public.property_appointments set status=p_status where id=p_appointment_id;

  insert into public.property_audit_log(actor_user_id,property_id,obligation_id,action,details)
  values(auth.uid(),v_appointment.property_id,v_appointment.obligation_id,'appointment_status_changed',
    jsonb_build_object('appointment_id',p_appointment_id,'from',v_appointment.status,'to',p_status));
end;
$$;

-- Replace the claim handler so a successful claim queues a booking confirmation DM.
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
  v_row record;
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

  for v_row in
    update public.property_appointments
    set assigned_agent_id=v_agent_id,
        claimed_by_discord_id=trim(p_claimed_by_discord_id),
        tickety_claimed_at=now(),
        status='confirmed'
    where discord_ticket_id=trim(p_ticket_id)
      and status in ('requested','booked')
      and (assigned_agent_id is null or assigned_agent_id=v_agent_id)
    returning id,property_id,obligation_id,owner_name,owner_discord_id,scheduled_at
  loop
    v_count := v_count + 1;

    insert into public.property_audit_log(actor_user_id,property_id,obligation_id,action,details)
    values(null,v_row.property_id,v_row.obligation_id,'appointment_tickety_claimed',
      jsonb_build_object('appointment_id',v_row.id,'ticket_id',p_ticket_id,
        'claimed_by_discord_id',p_claimed_by_discord_id,'agent_id',v_agent_id));

    if nullif(trim(coalesce(v_row.owner_discord_id,'')),'') is not null then
      insert into public.property_discord_notifications(
        event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content
      ) values(
        'appointment_confirmed:'||v_row.id::text,v_row.owner_discord_id,'owner',v_row.property_id,v_row.obligation_id,
        'PRIME CITY APPOINTMENT CONFIRMED: Your appointment for '||v_row.owner_name||
        ' is scheduled for '||to_char(v_row.scheduled_at at time zone 'Africa/Lagos','DD Mon YYYY HH12:MI AM')||
        ' WAT. Your assigned estate agent has claimed the Tickety ticket.'
      ) on conflict(event_key,recipient_discord_id) do nothing;
    end if;

    insert into public.property_discord_notifications(
      event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content
    )
    select 'appointment_confirmed:'||v_row.id::text,a.discord_user_id,'agent',v_row.property_id,v_row.obligation_id,
      'PRIME CITY APPOINTMENT ASSIGNED: You claimed the Tickety ticket for '||v_row.owner_name||
      '. Appointment: '||to_char(v_row.scheduled_at at time zone 'Africa/Lagos','DD Mon YYYY HH12:MI AM')||' WAT.'
    from public.agents a
    where a.id=v_agent_id and nullif(trim(coalesce(a.discord_user_id,'')),'') is not null
    on conflict(event_key,recipient_discord_id) do nothing;
  end loop;

  return v_count;
end;
$$;

revoke all on function public.update_property_appointment_status(uuid,text) from public;
grant execute on function public.update_property_appointment_status(uuid,text) to authenticated;
revoke all on function public.process_property_tickety_claim(text,text) from public,anon,authenticated;
grant execute on function public.process_property_tickety_claim(text,text) to service_role;

commit;
