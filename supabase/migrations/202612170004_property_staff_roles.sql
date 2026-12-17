-- PRIME CITY: explicit staff-role assignment controls.
-- Admins may assign staff roles, but admin status alone never grants approval rights.

begin;

create or replace function public.admin_set_staff_role(
  p_user_id uuid,
  p_staff_role text
) returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or public.current_user_role() <> 'admin' then
    raise exception 'Only an administrator can assign staff roles';
  end if;

  if p_staff_role not in (
    'Junior Estate Agent',
    'Estate Agent',
    'Senior Estate Agent',
    'Head of Real Estate'
  ) then
    raise exception 'Invalid staff role';
  end if;

  update public.profiles
  set staff_role = p_staff_role
  where user_id = p_user_id;

  if not found then
    raise exception 'Staff profile not found';
  end if;

  insert into public.property_audit_log(actor_user_id,action,details)
  values (
    auth.uid(),
    'staff_role_assigned',
    jsonb_build_object('target_user_id',p_user_id,'staff_role',p_staff_role)
  );
end;
$$;

revoke all on function public.admin_set_staff_role(uuid,text) from public;
grant execute on function public.admin_set_staff_role(uuid,text) to authenticated;

commit;
