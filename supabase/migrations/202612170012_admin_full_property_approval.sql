-- PRIME CITY: grant existing admin accounts full property/tax approval authority.
-- Admin status comes from profiles.role='admin'; staff_role remains reserved for property leadership.
-- Admins may approve their own submissions. Senior property roles retain the no-self-approval rule.
begin;

create or replace function public.review_property(
  p_property_id uuid,
  p_approve boolean,
  p_reason text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_property public.properties%rowtype;
  v_is_admin boolean := public.current_user_role() = 'admin';
begin
  if auth.uid() is null or (
    not v_is_admin
    and public.current_staff_role() not in ('Head of Real Estate','Senior Estate Agent')
  ) then
    raise exception 'Admin, Head of Real Estate or Senior Estate Agent permission required';
  end if;

  select * into v_property
  from public.properties
  where id = p_property_id
  for update;

  if not found or v_property.status <> 'pending' then
    raise exception 'Property is not awaiting review';
  end if;

  if not v_is_admin and v_property.submitted_by = auth.uid() then
    raise exception 'You cannot approve your own submission';
  end if;

  if p_approve then
    update public.properties
    set status='active', approved_by=auth.uid(), approved_at=now(), updated_at=now()
    where id=p_property_id;

    insert into public.property_tax_obligations
      (property_id,period_start,period_end,due_date,tax_rate,amount_due)
    values
      (p_property_id,v_property.purchased_on,v_property.purchased_on+6,
       v_property.purchased_on+7,0.0300,round(v_property.purchase_price*0.03,2))
    on conflict(property_id,period_start) do nothing;
  else
    update public.properties set status='rejected',updated_at=now()
    where id=p_property_id;
  end if;

  insert into public.property_audit_log(actor_user_id,property_id,action,details)
  values(
    auth.uid(),p_property_id,
    case when p_approve then 'property_approved' else 'property_rejected' end,
    jsonb_build_object('reason',nullif(trim(coalesce(p_reason,'')),''),'reviewed_by_admin',v_is_admin)
  );
end;
$$;

create or replace function public.review_property_tax_payment(
  p_payment_id uuid,
  p_approve boolean,
  p_reason text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_payment public.property_tax_payments%rowtype;
  v_due numeric(14,2);
  v_paid numeric(14,2);
  v_obligation_id uuid;
  v_is_admin boolean := public.current_user_role() = 'admin';
begin
  if auth.uid() is null or (
    not v_is_admin
    and public.current_staff_role() not in ('Head of Real Estate','Senior Estate Agent')
  ) then
    raise exception 'Admin, Head of Real Estate or Senior Estate Agent permission required';
  end if;

  select * into v_payment
  from public.property_tax_payments
  where id=p_payment_id
  for update;

  if not found or v_payment.status <> 'pending_approval' then
    raise exception 'Payment is not awaiting review';
  end if;

  if not v_is_admin and v_payment.submitted_by=auth.uid() then
    raise exception 'You cannot approve your own payment submission';
  end if;

  v_obligation_id:=v_payment.obligation_id;

  if p_approve then
    update public.property_tax_payments
    set status='approved',reviewed_by=auth.uid(),reviewed_at=now(),rejection_reason=null
    where id=p_payment_id;

    select amount_due into v_due
    from public.property_tax_obligations
    where id=v_obligation_id;

    select coalesce(sum(amount_received),0) into v_paid
    from public.property_tax_payments
    where obligation_id=v_obligation_id and status='approved';

    update public.property_tax_obligations
    set status=case when v_paid>=v_due then 'paid' else 'due' end
    where id=v_obligation_id;
  else
    update public.property_tax_payments
    set status='rejected',reviewed_by=auth.uid(),reviewed_at=now(),
        rejection_reason=nullif(trim(coalesce(p_reason,'')),'')
    where id=p_payment_id;

    update public.property_tax_obligations
    set status=case when due_date<current_date then 'overdue' else 'due' end
    where id=v_obligation_id and status<>'paid';
  end if;

  insert into public.property_audit_log(actor_user_id,obligation_id,payment_id,action,details)
  values(
    auth.uid(),v_obligation_id,p_payment_id,
    case when p_approve then 'payment_approved' else 'payment_rejected' end,
    jsonb_build_object('reason',nullif(trim(coalesce(p_reason,'')),''),'amount',v_payment.amount_received,'reviewed_by_admin',v_is_admin)
  );
end;
$$;

revoke all on function public.review_property(uuid,boolean,text) from public;
revoke all on function public.review_property_tax_payment(uuid,boolean,text) from public;
grant execute on function public.review_property(uuid,boolean,text) to authenticated;
grant execute on function public.review_property_tax_payment(uuid,boolean,text) to authenticated;

commit;
