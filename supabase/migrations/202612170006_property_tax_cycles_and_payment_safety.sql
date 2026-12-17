-- PRIME CITY Property & Tax: recurring weekly tax generation and safer payment accounting.
-- Run the generator once daily from a trusted scheduler using the Supabase service-role key.
-- The service-role key must never be placed in the browser.

begin;

create or replace function public.generate_property_tax_cycles(p_as_of date default (now() at time zone 'Africa/Lagos')::date)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_property record;
  v_period_start date;
  v_created integer := 0;
  v_rows integer;
begin
  if p_as_of is null then
    raise exception 'As-of date is required';
  end if;

  for v_property in
    select id, purchased_on, purchase_price
    from public.properties
    where status = 'active'
  loop
    v_period_start := v_property.purchased_on;

    -- Create every weekly obligation due up to seven days beyond the run date.
    while v_period_start + 7 <= p_as_of + 7 loop
      insert into public.property_tax_obligations
        (property_id, period_start, period_end, due_date, tax_rate, amount_due)
      values
        (v_property.id, v_period_start, v_period_start + 6, v_period_start + 7,
         0.0300, round(v_property.purchase_price * 0.03, 2))
      on conflict (property_id, period_start) do nothing;

      get diagnostics v_rows = row_count;
      v_created := v_created + v_rows;
      v_period_start := v_period_start + 7;
    end loop;
  end loop;

  update public.property_tax_obligations
  set status = 'overdue'
  where due_date < p_as_of and status = 'due';

  return v_created;
end;
$$;

-- This RPC is for a trusted scheduler only, never a signed-in browser user.
revoke all on function public.generate_property_tax_cycles(date) from public, anon, authenticated;
grant execute on function public.generate_property_tax_cycles(date) to service_role;

create or replace function public.submit_property_tax_payment(
  p_obligation_id uuid,
  p_amount numeric,
  p_payment_reference text default null
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_obligation public.property_tax_obligations%rowtype;
  v_committed numeric(14,2);
  v_id uuid;
begin
  if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
    raise exception 'Staff sign-in required';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'Payment amount must be greater than zero';
  end if;

  select * into v_obligation
  from public.property_tax_obligations
  where id = p_obligation_id
  for update;

  if not found or v_obligation.status in ('paid','waived') then
    raise exception 'Tax obligation not found or not payable';
  end if;

  select coalesce(sum(amount_received),0) into v_committed
  from public.property_tax_payments
  where obligation_id = p_obligation_id
    and status in ('approved','pending_approval');

  if p_amount > v_obligation.amount_due - v_committed then
    raise exception 'Payment exceeds the remaining tax balance';
  end if;

  insert into public.property_tax_payments
    (obligation_id,amount_received,payment_reference,submitted_by)
  values
    (p_obligation_id,p_amount,nullif(trim(coalesce(p_payment_reference,'')),''))
  returning id into v_id;

  update public.property_tax_obligations
  set status = 'payment_pending_approval'
  where id = p_obligation_id;

  insert into public.property_audit_log
    (actor_user_id,obligation_id,payment_id,action,details)
  values
    (auth.uid(),p_obligation_id,v_id,'payment_submitted',
     jsonb_build_object('amount',p_amount,'remaining_before_submission',v_obligation.amount_due-v_committed));

  return v_id;
end;
$$;

create or replace function public.review_property_tax_payment(
  p_payment_id uuid,
  p_approve boolean,
  p_reason text default null
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_payment public.property_tax_payments%rowtype;
  v_obligation public.property_tax_obligations%rowtype;
  v_paid numeric(14,2);
  v_pending boolean;
begin
  if auth.uid() is null or public.current_staff_role() not in ('Head of Real Estate','Senior Estate Agent') then
    raise exception 'Only Head of Real Estate or Senior Estate Agent can approve payments';
  end if;

  select * into v_payment
  from public.property_tax_payments
  where id = p_payment_id
  for update;

  if not found or v_payment.status <> 'pending_approval' then
    raise exception 'Payment is not awaiting review';
  end if;
  if v_payment.submitted_by = auth.uid() then
    raise exception 'You cannot approve your own payment submission';
  end if;

  select * into v_obligation
  from public.property_tax_obligations
  where id = v_payment.obligation_id
  for update;

  if p_approve then
    update public.property_tax_payments
    set status='approved', reviewed_by=auth.uid(), reviewed_at=now(), rejection_reason=null
    where id=p_payment_id;
  else
    update public.property_tax_payments
    set status='rejected', reviewed_by=auth.uid(), reviewed_at=now(),
        rejection_reason=nullif(trim(coalesce(p_reason,'')),'')
    where id=p_payment_id;
  end if;

  select coalesce(sum(amount_received),0) into v_paid
  from public.property_tax_payments
  where obligation_id=v_payment.obligation_id and status='approved';

  select exists(
    select 1 from public.property_tax_payments
    where obligation_id=v_payment.obligation_id and status='pending_approval'
  ) into v_pending;

  update public.property_tax_obligations
  set status = case
    when v_paid >= amount_due then 'paid'
    when v_pending then 'payment_pending_approval'
    when due_date < (now() at time zone 'Africa/Lagos')::date then 'overdue'
    else 'due'
  end
  where id=v_payment.obligation_id;

  insert into public.property_audit_log
    (actor_user_id,obligation_id,payment_id,action,details)
  values
    (auth.uid(),v_payment.obligation_id,p_payment_id,
     case when p_approve then 'payment_approved' else 'payment_rejected' end,
     jsonb_build_object('reason',nullif(trim(coalesce(p_reason,'')),''),'amount',v_payment.amount_received));
end;
$$;

revoke all on function public.submit_property_tax_payment(uuid,numeric,text) from public;
revoke all on function public.review_property_tax_payment(uuid,boolean,text) from public;
grant execute on function public.submit_property_tax_payment(uuid,numeric,text) to authenticated;
grant execute on function public.review_property_tax_payment(uuid,boolean,text) to authenticated;

commit;
