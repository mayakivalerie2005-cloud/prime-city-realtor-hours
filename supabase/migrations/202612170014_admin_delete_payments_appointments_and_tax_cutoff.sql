begin;
create or replace function public.submit_property_tax_payment(p_obligation_id uuid,p_amount numeric,p_payment_reference text default null)
returns uuid language plpgsql security definer set search_path=public as $$
declare v_obligation public.property_tax_obligations%rowtype; v_committed numeric(14,2); v_id uuid; v_is_admin boolean;
begin
 if auth.uid() is null or public.current_user_role() not in ('admin','agent') then raise exception 'Staff sign-in required'; end if;
 v_is_admin:=public.current_user_role()='admin';
 if p_amount is null or p_amount<=0 then raise exception 'Payment amount must be greater than zero'; end if;
 select * into v_obligation from public.property_tax_obligations where id=p_obligation_id for update;
 if not found or v_obligation.status in ('paid','waived') then raise exception 'Tax obligation not found or not payable'; end if;
 if not v_is_admin and (now() at time zone 'Africa/Lagos')::date > v_obligation.due_date-2 then
  raise exception 'Tax payments must be submitted at least 2 days before the selected due date. Contact an Admin for an override.';
 end if;
 select coalesce(sum(amount_received),0) into v_committed from public.property_tax_payments where obligation_id=p_obligation_id and status in ('approved','pending_approval');
 if p_amount>v_obligation.amount_due-v_committed then raise exception 'Payment exceeds the remaining tax balance'; end if;
 insert into public.property_tax_payments(obligation_id,amount_received,payment_reference,submitted_by)
 values(p_obligation_id,p_amount,nullif(trim(coalesce(p_payment_reference,'')),'')) returning id into v_id;
 update public.property_tax_obligations set status='payment_pending_approval' where id=p_obligation_id;
 insert into public.property_audit_log(actor_user_id,obligation_id,payment_id,action,details)
 values(auth.uid(),p_obligation_id,v_id,'payment_submitted',jsonb_build_object('amount',p_amount,'remaining_before_submission',v_obligation.amount_due-v_committed));
 return v_id;
end; $$;
create or replace function public.admin_delete_tax_payment(p_payment_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare v_obligation_id uuid; v_paid numeric(14,2); v_pending boolean; v_due_date date; v_amount_due numeric(14,2);
begin
 if auth.uid() is null or public.current_user_role()<>'admin' then raise exception 'Only Admin can delete payment records'; end if;
 select obligation_id into v_obligation_id from public.property_tax_payments where id=p_payment_id for update;
 if not found then raise exception 'Payment record not found'; end if;
 select due_date,amount_due into v_due_date,v_amount_due from public.property_tax_obligations where id=v_obligation_id for update;
 delete from public.property_discord_notifications where payment_id=p_payment_id;
 delete from public.property_audit_log where payment_id=p_payment_id;
 delete from public.property_tax_payments where id=p_payment_id;
 select coalesce(sum(amount_received),0) into v_paid from public.property_tax_payments where obligation_id=v_obligation_id and status='approved';
 select exists(select 1 from public.property_tax_payments where obligation_id=v_obligation_id and status='pending_approval') into v_pending;
 update public.property_tax_obligations set status=case when v_paid>=v_amount_due then 'paid' when v_pending then 'payment_pending_approval' when v_due_date<(now() at time zone 'Africa/Lagos')::date then 'overdue' else 'due' end where id=v_obligation_id;
 insert into public.property_audit_log(actor_user_id,obligation_id,action,details) values(auth.uid(),v_obligation_id,'payment_record_deleted',jsonb_build_object('deleted_payment_id',p_payment_id));
end; $$;
create or replace function public.admin_delete_property_appointment(p_appointment_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare v_appointment public.property_appointments%rowtype;
begin
 if auth.uid() is null or public.current_user_role()<>'admin' then raise exception 'Only Admin can delete appointments'; end if;
 select * into v_appointment from public.property_appointments where id=p_appointment_id for update;
 if not found then raise exception 'Appointment not found'; end if;
 delete from public.property_audit_log where action='appointment_requested' and details->>'appointment_id'=p_appointment_id::text;
 delete from public.property_appointments where id=p_appointment_id;
 insert into public.property_audit_log(actor_user_id,property_id,obligation_id,action,details)
 values(auth.uid(),v_appointment.property_id,v_appointment.obligation_id,'appointment_deleted',jsonb_build_object('appointment_id',p_appointment_id));
end; $$;
revoke all on function public.admin_delete_tax_payment(uuid) from public,anon;
revoke all on function public.admin_delete_property_appointment(uuid) from public,anon;
grant execute on function public.admin_delete_tax_payment(uuid) to authenticated;
grant execute on function public.admin_delete_property_appointment(uuid) to authenticated;
commit;