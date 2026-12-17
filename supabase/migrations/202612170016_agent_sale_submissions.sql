-- Allow agents to submit sales for admin approval.
-- Agents can submit only against their own linked agent record.
-- Every submission starts as pending; only admins can confirm it as sold.

begin;

create or replace function public.submit_property_sale(
  p_property_ref text,
  p_amount numeric,
  p_sold_at date,
  p_agent_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
  v_agent_id uuid;
  v_sale_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Please sign in to submit a sale.';
  end if;

  select role, agent_id
    into v_role, v_agent_id
  from public.profiles
  where user_id = auth.uid();

  if v_role not in ('admin','agent') then
    raise exception 'Staff access required.';
  end if;

  if v_role = 'agent' then
    v_agent_id := v_agent_id;
  else
    v_agent_id := p_agent_id;
  end if;

  if v_agent_id is null then
    raise exception 'Select the agent responsible for this sale.';
  end if;

  if not exists (
    select 1 from public.agents
    where id = v_agent_id and active = true and deleted_at is null
  ) then
    raise exception 'The selected agent is not active.';
  end if;

  if length(trim(coalesce(p_property_ref,''))) not between 1 and 120 then
    raise exception 'Enter a property reference (1–120 characters).';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'Sale amount must be greater than zero.';
  end if;
  if p_sold_at is null then
    raise exception 'Choose the sale date.';
  end if;

  insert into public.sales(agent_id, property_ref, amount, sold_at, status)
  values(v_agent_id, trim(p_property_ref), p_amount, p_sold_at, 'pending')
  returning id into v_sale_id;

  return v_sale_id;
end;
$$;

revoke all on function public.submit_property_sale(text,numeric,date,uuid) from public;
grant execute on function public.submit_property_sale(text,numeric,date,uuid) to authenticated;

commit;
