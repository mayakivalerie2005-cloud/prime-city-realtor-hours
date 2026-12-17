-- PRIME CITY: Admin-only permanent property deletion.
-- Deletes all linked tax, payment, appointment, notification and audit records in one transaction.
begin;

create or replace function public.admin_delete_property(p_property_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or public.current_user_role() <> 'admin' then
    raise exception 'Only Admin can permanently delete a property';
  end if;

  if not exists (
    select 1 from public.properties where id = p_property_id for update
  ) then
    raise exception 'Property not found';
  end if;

  -- Remove notifications first because they reference properties, obligations and payments.
  delete from public.property_discord_notifications n
  where n.property_id = p_property_id
     or n.obligation_id in (
       select id from public.property_tax_obligations where property_id = p_property_id
     )
     or n.payment_id in (
       select pay.id
       from public.property_tax_payments pay
       join public.property_tax_obligations o on o.id = pay.obligation_id
       where o.property_id = p_property_id
     );

  -- Remove audit history linked to this property and its tax/payment records.
  delete from public.property_audit_log a
  where a.property_id = p_property_id
     or a.obligation_id in (
       select id from public.property_tax_obligations where property_id = p_property_id
     )
     or a.payment_id in (
       select pay.id
       from public.property_tax_payments pay
       join public.property_tax_obligations o on o.id = pay.obligation_id
       where o.property_id = p_property_id
     );

  delete from public.property_appointments
  where property_id = p_property_id
     or obligation_id in (
       select id from public.property_tax_obligations where property_id = p_property_id
     );

  delete from public.property_tax_payments
  where obligation_id in (
    select id from public.property_tax_obligations where property_id = p_property_id
  );

  delete from public.property_tax_obligations
  where property_id = p_property_id;

  delete from public.properties
  where id = p_property_id;
end;
$$;

revoke all on function public.admin_delete_property(uuid) from public, anon;
grant execute on function public.admin_delete_property(uuid) to authenticated;

commit;
