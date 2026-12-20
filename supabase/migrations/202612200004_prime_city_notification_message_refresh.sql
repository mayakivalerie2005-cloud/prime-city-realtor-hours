-- PRIME CITY: refresh automatic and manual tax/payment Discord messages.
begin;

create or replace function public.enqueue_property_tax_reminders(
  p_as_of date default (now() at time zone 'Africa/Lagos')::date
) returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row record;
  v_count integer := 0;
  v_added integer;
  v_event text;
  v_message text;
  v_owner_id text;
  v_agent_id text;
  v_manager record;
  v_paid numeric(14,2);
  v_waived numeric(14,2);
  v_balance numeric(14,2);
  v_days integer;
begin
  for v_row in
    select o.id as obligation_id,o.due_date,o.amount_due,p.id as property_id,
           p.property_ref,p.owner_ic_name,p.owner_discord_id,p.assigned_agent_id
    from public.property_tax_obligations o
    join public.properties p on p.id=o.property_id
    where p.status='active' and o.status in ('due','overdue')
      and (o.due_date=p_as_of+2 or o.due_date=p_as_of or o.due_date<p_as_of)
  loop
    v_owner_id := nullif(trim(coalesce(v_row.owner_discord_id,'')),'');
    select nullif(trim(coalesce(a.discord_user_id,'')),'') into v_agent_id
      from public.agents a where a.id=v_row.assigned_agent_id and a.active=true;

    select coalesce(sum(amount_received),0) into v_paid
      from public.property_tax_payments
      where obligation_id=v_row.obligation_id and status='approved';
    select coalesce(sum(amount_waived),0) into v_waived
      from public.property_tax_waivers
      where obligation_id=v_row.obligation_id and retracted_at is null;
    v_balance := greatest(0,round(v_row.amount_due-v_paid-v_waived,2));
    if v_balance <= 0 then continue; end if;

    if v_row.due_date=p_as_of+2 then
      v_event := 'tax_due_2d:'||v_row.obligation_id::text;
      v_message := 'PRIME CITY R|E — PROPERTY TAX REMINDER'||E'\n\n'||
        'Just a reminder that the property tax payment for '||v_row.property_ref||
        ' is due in two days.'||E'\n'||
        'Due date: '||v_row.due_date::text||E'\n'||
        'Outstanding balance: $'||to_char(v_balance,'FM999,999,999,990.00')||E'\n\n'||
        'To arrange payment, please open a Property Management ticket in PRIME CITY Discord. Our management team will assist you. Please make arrangements before the due date. Payments are subject to management review and approval.';
    elsif v_row.due_date=p_as_of then
      v_event := 'tax_due_today:'||v_row.obligation_id::text;
      v_message := 'PRIME CITY R|E — PROPERTY TAX DUE TODAY'||E'\n\n'||
        'The property tax payment for '||v_row.property_ref||' is due today.'||E'\n'||
        'Due date: '||v_row.due_date::text||E'\n'||
        'Outstanding balance: $'||to_char(v_balance,'FM999,999,999,990.00')||E'\n\n'||
        'Please open a Property Management ticket in PRIME CITY Discord to arrange payment. If you have already submitted your payment, please allow management time to review and approve it.';
    else
      v_days := p_as_of-v_row.due_date;
      v_event := 'tax_overdue:'||v_row.obligation_id::text||':'||p_as_of::text;
      v_message := 'PRIME CITY R|E — OVERDUE PROPERTY TAX NOTICE'||E'\n\n'||
        'Our records show that the property tax payment for '||v_row.property_ref||' remains outstanding.'||E'\n'||
        'Original due date: '||v_row.due_date::text||E'\n'||
        'Overdue by: '||v_days||' day(s)'||E'\n'||
        'Outstanding balance: $'||to_char(v_balance,'FM999,999,999,990.00')||E'\n\n'||
        'Please open a Property Management ticket in PRIME CITY Discord as soon as possible to discuss and arrange payment. If payment has already been submitted, please allow management time to review it.'||E'\n\n'||
        'IMPORTANT — PROPERTY SEIZURE WARNING'||E'\n'||
        'Continued non-payment may result in further action, including seizure or repossession of the property, in accordance with PRIME CITY R|E property policies.';
    end if;

    if v_owner_id is not null then
      insert into public.property_discord_notifications(event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content)
      values(v_event,v_owner_id,'owner',v_row.property_id,v_row.obligation_id,v_message)
      on conflict(event_key,recipient_discord_id) do nothing;
      get diagnostics v_added = row_count; v_count := v_count + v_added;
    end if;

    if v_agent_id is not null then
      insert into public.property_discord_notifications(event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content)
      values(v_event,v_agent_id,'agent',v_row.property_id,v_row.obligation_id,v_message)
      on conflict(event_key,recipient_discord_id) do nothing;
      get diagnostics v_added = row_count; v_count := v_count + v_added;
    end if;

    if v_row.due_date<p_as_of then
      for v_manager in
        select distinct a.discord_user_id as discord_id,
          case when pr.staff_role in ('Head of Real Estate','Senior Estate Agent') then 'management' else 'staff' end as kind
        from public.profiles pr
        join public.agents a on a.id=pr.agent_id
        where pr.staff_role in ('Head of Real Estate','Senior Estate Agent')
           or pr.role in ('admin','agent')
      loop
        if nullif(trim(coalesce(v_manager.discord_id,'')),'') is not null then
          insert into public.property_discord_notifications(event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content)
          values(v_event,v_manager.discord_id,v_manager.kind,v_row.property_id,v_row.obligation_id,v_message)
          on conflict(event_key,recipient_discord_id) do nothing;
          get diagnostics v_added = row_count; v_count := v_count + v_added;
        end if;
      end loop;
    end if;
  end loop;
  return v_count;
end;
$$;

create or replace function public.enqueue_property_payment_approved(p_payment_id uuid)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v record;
  v_count integer := 0;
  v_added integer := 0;
  v_message text;
begin
  select pay.id as payment_id,o.id as obligation_id,o.due_date,p.id as property_id,
         p.property_ref,p.owner_discord_id,p.assigned_agent_id,pay.amount_received,
         pay.received_at
  into v
  from public.property_tax_payments pay
  join public.property_tax_obligations o on o.id=pay.obligation_id
  join public.properties p on p.id=o.property_id
  where pay.id=p_payment_id and pay.status='approved';

  if not found then return 0; end if;

  v_message := 'PRIME CITY R|E — PROPERTY TAX PAYMENT CONFIRMED'||E'\n\n'||
    'Your property tax payment has been reviewed and approved.'||E'\n\n'||
    'Property: '||v.property_ref||E'\n'||
    'Amount approved: $'||to_char(v.amount_received,'FM999,999,999,990.00')||E'\n'||
    'Payment date: '||to_char(v.received_at at time zone 'Africa/Lagos','DD Mon YYYY')||E'\n\n'||
    'Your payment has been recorded on the PRIME CITY property tax account. Thank you.';

  if nullif(trim(coalesce(v.owner_discord_id,'')),'') is not null then
    insert into public.property_discord_notifications(event_key,recipient_discord_id,recipient_type,property_id,obligation_id,payment_id,message_content)
    values('payment_approved:'||v.payment_id::text,v.owner_discord_id,'owner',v.property_id,v.obligation_id,v.payment_id,v_message)
    on conflict(event_key,recipient_discord_id) do nothing;
    get diagnostics v_count = row_count;
  end if;

  insert into public.property_discord_notifications(event_key,recipient_discord_id,recipient_type,property_id,obligation_id,payment_id,message_content)
  select 'payment_approved:'||v.payment_id::text,a.discord_user_id,'agent',v.property_id,v.obligation_id,v.payment_id,
    'PRIME CITY R|E — TAX PAYMENT APPROVED'||E'\n\n'||
    'A homeowner tax payment has been reviewed and approved.'||E'\n'||
    'Property: '||v.property_ref||E'\n'||
    'Amount approved: $'||to_char(v.amount_received,'FM999,999,999,990.00')||E'\n\n'||
    'The payment has been recorded in the PRIME CITY property tax account.'
  from public.agents a
  where a.id=v.assigned_agent_id and a.active=true
    and nullif(trim(coalesce(a.discord_user_id,'')),'') is not null
  on conflict(event_key,recipient_discord_id) do nothing;
  get diagnostics v_added = row_count;
  v_count := v_count + v_added;
  return v_count;
end;
$$;

create or replace function public.admin_queue_property_tax_notification(
  p_obligation_id uuid,
  p_kind text
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_obligation record;
  v_owner text;
  v_paid numeric(14,2);
  v_waived numeric(14,2);
  v_balance numeric(14,2);
  v_message text;
  v_id uuid;
  v_event text;
  v_days integer;
begin
  if auth.uid() is null or public.current_user_role() <> 'admin' then
    raise exception 'Only administrators can send manual homeowner tax notifications';
  end if;
  if p_kind not in ('two_day','due_today','overdue') then
    raise exception 'Invalid notification type';
  end if;

  select o.id,o.due_date,o.amount_due,o.status,p.id as property_id,
         p.property_ref,p.owner_discord_id,p.status as property_status
    into v_obligation
  from public.property_tax_obligations o
  join public.properties p on p.id=o.property_id
  where o.id=p_obligation_id
  for update of o;

  if not found then raise exception 'Tax obligation not found'; end if;
  if v_obligation.property_status <> 'active' or v_obligation.status in ('paid','waived') then
    raise exception 'This property tax obligation is not eligible for a reminder';
  end if;
  v_owner := nullif(trim(coalesce(v_obligation.owner_discord_id,'')),'');
  if v_owner is null then raise exception 'This homeowner has no linked Discord account'; end if;

  select coalesce(sum(amount_received),0) into v_paid
    from public.property_tax_payments
    where obligation_id=p_obligation_id and status='approved';
  select coalesce(sum(amount_waived),0) into v_waived
    from public.property_tax_waivers
    where obligation_id=p_obligation_id and retracted_at is null;
  v_balance := greatest(0,round(v_obligation.amount_due-v_paid-v_waived,2));
  if v_balance <= 0 then raise exception 'There is no outstanding tax balance to notify'; end if;

  if p_kind='two_day' then
    v_message := 'PRIME CITY R|E — PROPERTY TAX REMINDER'||E'\n\n'||
      'Just a reminder that the property tax payment for '||v_obligation.property_ref||
      ' is due in two days.'||E'\n'||
      'Due date: '||v_obligation.due_date::text||E'\n'||
      'Outstanding balance: $'||to_char(v_balance,'FM999,999,999,990.00')||E'\n\n'||
      'To arrange payment, please open a Property Management ticket in PRIME CITY Discord. Our management team will assist you. Please make arrangements before the due date. Payments are subject to management review and approval.';
  elsif p_kind='due_today' then
    v_message := 'PRIME CITY R|E — PROPERTY TAX DUE TODAY'||E'\n\n'||
      'The property tax payment for '||v_obligation.property_ref||' is due today.'||E'\n'||
      'Due date: '||v_obligation.due_date::text||E'\n'||
      'Outstanding balance: $'||to_char(v_balance,'FM999,999,999,990.00')||E'\n\n'||
      'Please open a Property Management ticket in PRIME CITY Discord to arrange payment. If you have already submitted your payment, please allow management time to review and approve it.';
  else
    v_days := (now() at time zone 'Africa/Lagos')::date-v_obligation.due_date;
    v_message := 'PRIME CITY R|E — OVERDUE PROPERTY TAX NOTICE'||E'\n\n'||
      'Our records show that the property tax payment for '||v_obligation.property_ref||' remains outstanding.'||E'\n'||
      'Original due date: '||v_obligation.due_date::text||E'\n'||
      'Overdue by: '||v_days||' day(s)'||E'\n'||
      'Outstanding balance: $'||to_char(v_balance,'FM999,999,999,990.00')||E'\n\n'||
      'Please open a Property Management ticket in PRIME CITY Discord as soon as possible to discuss and arrange payment. If payment has already been submitted, please allow management time to review it.'||E'\n\n'||
      'IMPORTANT — PROPERTY SEIZURE WARNING'||E'\n'||
      'Continued non-payment may result in further action, including seizure or repossession of the property, in accordance with PRIME CITY R|E property policies.';
  end if;

  v_event := 'manual_tax:'||p_kind||':'||p_obligation_id::text||':'||gen_random_uuid()::text;
  insert into public.property_discord_notifications(
    event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content
  ) values(v_event,v_owner,'owner',v_obligation.property_id,p_obligation_id,v_message)
  returning id into v_id;

  insert into public.property_audit_log(actor_user_id,obligation_id,action,details)
  values(auth.uid(),p_obligation_id,'manual_tax_notification_queued',
    jsonb_build_object('notification_id',v_id,'kind',p_kind,'recipient_discord_id',v_owner,'outstanding_amount',v_balance));
  return v_id;
end;
$$;

revoke all on function public.admin_queue_property_tax_notification(uuid,text) from public, anon;
grant execute on function public.admin_queue_property_tax_notification(uuid,text) to authenticated;

commit;
