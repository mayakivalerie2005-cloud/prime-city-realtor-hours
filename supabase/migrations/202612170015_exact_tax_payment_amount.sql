begin;

create or replace function public.submit_property_tax_payment(
  p_obligation_id uuid,
  p_amount numeric,
  p_payment_reference text default null
)
returns uuid
language plpgsql
security definer
set search_path=public
as $$
declare
  v_obligation public.property_tax_obligations%rowtype;
  v_committed numeric(14,2);
  v_remaining numeric(14,2);
  v_id uuid;
  v_is_admin boolean;
begin
  if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
    raise exception 'Staff sign-in required';
  end if;

  v_is_admin := public.current_user_role() = 'admin';

  if p_amount is null or p_amount <= 0 then
    raise exception 'Payment amount must be greater than zero';
  end if;

  select *
    into v_obligation
    from public.property_tax_obligations
   where id = p_obligation_id
   for update;

  if not found or v_obligation.status in ('paid','waived') then
    raise exception 'Tax obligation not found or not payable';
  end if;

  if not v_is_admin
     and (now() at time zone 'Africa/Lagos')::date < v_obligation.due_date - 2 then
    raise exception 'This tax period cannot be paid until 2 days before its due date. Contact an Admin for an override.';
  end if;

  select coalesce(sum(amount_received),0)
    into v_committed
    from public.property_tax_payments
   where obligation_id = p_obligation_id
     and status in ('approved','pending_approval');

  v_remaining := round(v_obligation.amount_due - v_committed, 2);

  if v_remaining <= 0 then
    raise exception 'This tax obligation has no outstanding balance.';
  end if;

  if round(p_amount,2) <> v_remaining then
    raise exception 'The payment must exactly match the outstanding tax balance of ' || v_remaining::text;
  end if;

  insert into public.property_tax_payments(
    obligation_id,
    amount_received,
    payment_reference,
    submitted_by
  )
  values(
    p_obligation_id,
    round(p_amount,2),
    nullif(trim(coalesce(p_payment_reference,'')),''),
    auth.uid()
  )
  returning id into v_id;

  update public.property_tax_obligations
     set status = 'payment_pending_approval'
   where id = p_obligation_id;

  insert into public.property_audit_log(
    actor_user_id,
    obligation_id,
    payment_id,
    action,
    details
  )
  values(
    auth.uid(),
    p_obligation_id,
    v_id,
    'payment_submitted',
    jsonb_build_object(
      'amount', round(p_amount,2),
      'remaining_before_submission', v_remaining
    )
  );

  return v_id;
end;
$$;

commit;
