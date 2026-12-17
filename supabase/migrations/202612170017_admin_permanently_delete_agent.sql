-- Permanently delete an agent and their linked individual records.
-- Weekly payroll run summaries remain as historical agency totals.

begin;

create or replace function public.admin_permanently_delete_agent(p_agent_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or public.current_user_role() <> 'admin' then
    raise exception 'Administrator access required.';
  end if;

  if p_agent_id is null then
    raise exception 'Select an agent to delete.';
  end if;

  if not exists (select 1 from public.agents where id = p_agent_id) then
    raise exception 'Agent not found.';
  end if;

  -- Delete the linked Supabase Auth user(s); profile rows cascade with the auth user.
  delete from auth.users
  where id in (select user_id from public.profiles where agent_id = p_agent_id);

  -- Remove any remaining app profile link.
  delete from public.profiles where agent_id = p_agent_id;

  -- Individual history is removed permanently. Weekly agency payroll snapshots remain.
  delete from public.sales where agent_id = p_agent_id;
  delete from public.payroll_agent_rows where agent_id = p_agent_id;
  delete from public.agents where id = p_agent_id;
end;
$$;

revoke all on function public.admin_permanently_delete_agent(uuid) from public;
grant execute on function public.admin_permanently_delete_agent(uuid) to authenticated;

commit;
