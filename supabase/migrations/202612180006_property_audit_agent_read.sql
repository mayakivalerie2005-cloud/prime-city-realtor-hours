-- Permit authenticated PRIME CITY staff to SELECT audit records.
-- Row-level security still limits visibility to authenticated staff roles.
-- No INSERT, UPDATE, or DELETE privileges are granted.
grant select on table public.property_audit_log to authenticated;

drop policy if exists "property audit authorised read" on public.property_audit_log;
drop policy if exists "staff read property audit" on public.property_audit_log;

create policy "staff read property audit"
  on public.property_audit_log for select to authenticated
  using (public.current_user_role() in ('admin','agent'));
