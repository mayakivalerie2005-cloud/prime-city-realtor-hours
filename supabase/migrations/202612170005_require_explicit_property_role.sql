-- Require an explicit property staff_role for approvals.
-- An agent's payroll rank must never automatically grant property approval power.
create or replace function public.current_staff_role()
returns text language sql stable security definer set search_path = public
as $$
  select p.staff_role
  from public.profiles p
  where p.user_id = auth.uid()
$$;
revoke all on function public.current_staff_role() from public;
grant execute on function public.current_staff_role() to authenticated;
