-- PRIME CITY: admin-only manual tax notification controls and audit trail.
begin;

drop policy if exists "property notifications management read" on public.property_discord_notifications;
create policy "property notifications admin read"
  on public.property_discord_notifications for select to authenticated
  using (public.current_user_role() = 'admin');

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
    where obligation_id=p_obligation_id and status in ('approved','pending_approval');
  select coalesce(sum(amount_waived),0) into v_waived
    from public.property_tax_waivers
    where obligation_id=p_obligation_id and retracted_at is null;
  v_balance := greatest(0,round(v_obligation.amount_due-v_paid-v_waived,2));
  if v_balance <= 0 then raise exception 'There is no outstanding tax balance to notify'; end if;

  if p_kind='two_day' then
    v_message := 'PRIME CITY REAL ESTATE'||E'\\n\\n'||'TAX REMINDER — DUE IN 2 DAYS'||E'\\n'||
      'Property: '||v_obligation.property_ref||E'\\n'||'Due date: '||v_obligation.due_date::text||E'\\n'||
      'Outstanding amount: $'||to_char(v_balance,'FM999,999,999,990.00')||E'\\n\\n'||
      'Please contact PRIME CITY Real Estate through your property management ticket to arrange payment. Payments must follow the official process and are subject to management approval.';
  elsif p_kind='due_today' then
    v_message := 'PRIME CITY REAL ESTATE'||E'\\n\\n'||'TAX PAYMENT DUE TODAY'||E'\\n'||
      'Property: '||v_obligation.property_ref||E'\\n'||'Due date: '||v_obligation.due_date::text||E'\\n'||
      'Outstanding amount: $'||to_char(v_balance,'FM999,999,999,990.00')||E'\\n\\n'||
      'Please contact PRIME CITY Real Estate through your property management ticket to arrange payment. Payments must follow the official process and are subject to management approval.';
  else
    v_message := 'PRIME CITY REAL ESTATE'||E'\\n\\n'||'🚨 FINAL OVERDUE PROPERTY TAX NOTICE'||E'\\n'||
      'Property: '||v_obligation.property_ref||E'\\n'||'Original due date: '||v_obligation.due_date::text||E'\\n'||
      'Outstanding amount: $'||to_char(v_balance,'FM999,999,999,990.00')||E'\\n'||
      'Status: OVERDUE'||E'\\n\\n'||
      'Please contact PRIME CITY Real Estate through your property management ticket immediately to arrange payment. All payments are subject to management approval.'||E'\\n\\n'||
      'IMPORTANT — PROPERTY SEIZURE WARNING'||E'\\n'||
      'Failure to settle outstanding property tax may result in the seizure and repossession of your property by PRIME CITY Real Estate in accordance with the property tax and ownership policies.';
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
