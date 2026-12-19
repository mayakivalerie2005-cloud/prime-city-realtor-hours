-- Allow authorised property staff to resolve the assigned agent's display name
-- without granting broad read access to the agents table.
begin;

create or replace function public.get_property_appointment_agent_names(
  p_appointment_ids uuid[]
)
returns table (
  appointment_id uuid,
  agent_name text
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not exists (
    select 1
    from public.profiles p
    where p.user_id = auth.uid()
      and p.role in ('admin', 'agent')
  ) then
    raise exception 'Authorised property staff access required.';
  end if;

  return query
  select pa.id, a.name
  from public.property_appointments pa
  join public.agents a on a.id = pa.assigned_agent_id
  where pa.id = any(coalesce(p_appointment_ids, array[]::uuid[]));
end;
$$;

revoke all on function public.get_property_appointment_agent_names(uuid[]) from public, anon;
grant execute on function public.get_property_appointment_agent_names(uuid[]) to authenticated;

commit;
