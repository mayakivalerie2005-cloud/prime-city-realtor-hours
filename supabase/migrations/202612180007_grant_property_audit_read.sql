-- Give authenticated PRIME CITY staff the SQL table privilege needed to read the audit.
-- Row-level security still limits access to signed-in staff with an admin/agent profile.
grant select on table public.property_audit_log to authenticated;

drop policy if exists "property audit authorised read" on public.property_audit_log;
drop policy if exists "staff read property audit" on public.property_audit_log;
create policy "staff read property audit"
  on public.property_audit_log for select to authenticated
  using (public.current_user_role() in ('admin','agent'));
