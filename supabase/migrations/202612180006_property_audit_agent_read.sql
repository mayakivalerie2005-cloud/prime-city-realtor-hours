-- Allow all authenticated PRIME CITY staff accounts to view the property audit history.
-- Audit records remain read-only to staff; existing write permissions and audit functions are unchanged.
drop policy if exists "property audit authorised read" on public.property_audit_log;
drop policy if exists "staff read property audit" on public.property_audit_log;
create policy "staff read property audit"
  on public.property_audit_log for select to authenticated
  using (public.current_user_role() in ('admin','agent'));
