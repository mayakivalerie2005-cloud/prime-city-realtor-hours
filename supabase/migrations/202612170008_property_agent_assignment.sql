-- PRIME CITY: assign a responsible agent to each registered property.
begin;

create or replace function public.assign_property_agent(p_property_id uuid,p_agent_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_old_agent uuid;
begin
  if auth.uid() is null or public.current_user_role() not in ('admin','agent') then
    raise exception 'Staff sign-in required';
  end if;
  if p_agent_id is not null and not exists(select 1 from public.agents where id=p_agent_id and active=true) then
    raise exception 'Selected agent is not active';
  end if;

  update public.properties
  set assigned_agent_id=p_agent_id,updated_at=now()
  where id=p_property_id
  returning assigned_agent_id into v_old_agent;

  if not found then raise exception 'Property not found'; end if;

  insert into public.property_audit_log(actor_user_id,property_id,action,details)
  values(auth.uid(),p_property_id,'property_agent_assigned',
    jsonb_build_object('assigned_agent_id',v_old_agent));
end;
$$;

revoke all on function public.assign_property_agent(uuid,uuid) from public;
grant execute on function public.assign_property_agent(uuid,uuid) to authenticated;

commit;
