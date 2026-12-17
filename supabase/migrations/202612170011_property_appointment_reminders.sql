-- PRIME CITY: queue 24-hour appointment reminders for owners and assigned agents.
begin;

create or replace function public.enqueue_property_appointment_reminders(p_as_of timestamptz default now())
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v record;
  v_count integer := 0;
  v_added integer;
  v_event text;
  v_message text;
begin
  for v in
    select pa.id,pa.property_id,pa.obligation_id,pa.owner_name,pa.owner_discord_id,
           pa.assigned_agent_id,pa.scheduled_at,p.property_ref
    from public.property_appointments pa
    join public.properties p on p.id=pa.property_id
    where pa.status in ('confirmed','booked')
      and pa.scheduled_at between p_as_of + interval '23 hours 30 minutes'
                               and p_as_of + interval '24 hours 30 minutes'
  loop
    v_event := 'appointment_reminder_24h:'||v.id::text;
    v_message := 'PRIME CITY APPOINTMENT REMINDER: Your appointment for property '||v.property_ref||
      ' is scheduled for '||to_char(v.scheduled_at at time zone 'Africa/Lagos','DD Mon YYYY HH12:MI AM')||
      ' WAT (about 24 hours from now).';

    if nullif(trim(coalesce(v.owner_discord_id,'')),'') is not null then
      insert into public.property_discord_notifications(
        event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content
      ) values(v_event,v.owner_discord_id,'owner',v.property_id,v.obligation_id,v_message)
      on conflict(event_key,recipient_discord_id) do nothing;
      get diagnostics v_added = row_count;
      v_count := v_count + v_added;
    end if;

    insert into public.property_discord_notifications(
      event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content
    )
    select v_event,a.discord_user_id,'agent',v.property_id,v.obligation_id,
      'PRIME CITY APPOINTMENT REMINDER: You are assigned to the appointment for '||v.owner_name||
      ' at '||to_char(v.scheduled_at at time zone 'Africa/Lagos','DD Mon YYYY HH12:MI AM')||' WAT.'
    from public.agents a
    where a.id=v.assigned_agent_id and a.active=true
      and nullif(trim(coalesce(a.discord_user_id,'')),'') is not null
    on conflict(event_key,recipient_discord_id) do nothing;
    get diagnostics v_added = row_count;
    v_count := v_count + v_added;
  end loop;

  return v_count;
end;
$$;

revoke all on function public.enqueue_property_appointment_reminders(timestamptz) from public,anon,authenticated;
grant execute on function public.enqueue_property_appointment_reminders(timestamptz) to service_role;

commit;
