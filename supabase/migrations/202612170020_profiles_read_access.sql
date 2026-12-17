-- PRIME CITY: allow authenticated staff to read their own profile,
-- and allow administrators to read staff profiles for the Staff Roles panel.
begin;

grant select on table public.profiles to authenticated;

alter table public.profiles enable row level security;

drop policy if exists "prime city staff read profiles" on public.profiles;
create policy "prime city staff read profiles"
on public.profiles
for select
to authenticated
using (
  user_id = auth.uid()
  or public.current_user_role() = 'admin'
);

commit;
