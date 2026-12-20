-- PRIME CITY: consistent wording for the administrator's manual paid-confirmation fallback.
begin;

create or replace function public.admin_queue_payment_confirmation(
  p_payment_id uuid
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v record;
  v_id uuid;
begin
  if auth.uid() is null or public.current_user_role() <> 'admin' then
    raise exception 'Only administrators can send payment confirmations';
  end if;

  select pay.id as payment_id, pay.amount_received, pay.payment_reference,
         pay.received_at, pay.status, o.id as obligation_id,
         p.id as property_id, p.property_ref, p.owner_discord_id
    into v
  from public.property_tax_payments pay
  join public.property_tax_obligations o on o.id = pay.obligation_id
  join public.properties p on p.id = o.property_id
  where pay.id = p_payment_id
  for update of pay;

  if not found then raise exception 'Payment record not found'; end if;
  if v.status <> 'approved' then
    raise exception 'Only approved payments can receive a payment confirmation';
  end if;
  if nullif(trim(coalesce(v.owner_discord_id, '')), '') is null then
    raise exception 'This homeowner has no linked Discord account';
  end if;

  insert into public.property_discord_notifications(
    event_key, recipient_discord_id, recipient_type, property_id,
    obligation_id, payment_id, message_content
  ) values (
    'admin_payment_confirmation:' || v.payment_id::text || ':' || gen_random_uuid()::text,
    v.owner_discord_id, 'owner', v.property_id, v.obligation_id,
    v.payment_id,
    'PRIME CITY R|E — PROPERTY TAX PAYMENT CONFIRMED' || E'\n\n' ||
    'Your property tax payment has been reviewed and approved.' || E'\n\n' ||
    'Property: ' || v.property_ref || E'\n' ||
    'Amount approved: $' || to_char(v.amount_received, 'FM999,999,999,990.00') || E'\n' ||
    'Payment date: ' || to_char(v.received_at at time zone 'Africa/Lagos', 'DD Mon YYYY') || E'\n\n' ||
    'Your payment has been recorded on the PRIME CITY property tax account. Thank you.'
  ) returning id into v_id;

  insert into public.property_audit_log(actor_user_id, obligation_id, payment_id, action, details)
  values(auth.uid(), v.obligation_id, v.payment_id, 'manual_payment_confirmation_queued',
    jsonb_build_object('notification_id', v_id, 'property_ref', v.property_ref));

  return v_id;
end;
$$;

revoke all on function public.admin_queue_payment_confirmation(uuid) from public, anon;
grant execute on function public.admin_queue_payment_confirmation(uuid) to authenticated;

commit;
