-- Allow an agent to correct their own sale submission while it is still awaiting approval.
-- Approved sales cannot be edited by agents; management must handle any post-approval correction.

begin;

create or replace function public.agent_edit_pending_property_sale(
  p_sale_id uuid,
  p_property_ref text,
  p_amount numeric,
  p_sold_at date
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
  v_agent_id uuid;
  v_updated_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Please sign in to edit a sale.';
  end if;

  select role, agent_id
    into v_role, v_agent_id
  from public.profiles
  where user_id = auth.uid();

  if v_role <> 'agent' or v_agent_id is null then
    raise exception 'Only the agent who submitted this sale can edit it.';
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

  update public.sales
     set property_ref = trim(p_property_ref),
         amount = p_amount,
         sold_at = p_sold_at
   where id = p_sale_id
     and agent_id = v_agent_id
     and status = 'pending'
  returning id into v_updated_id;

  if v_updated_id is null then
    raise exception 'This sale is no longer editable. Only your own pending submissions can be changed.';
  end if;

  return jsonb_build_object('success', true, 'sale_id', v_updated_id);
end;
$$;

revoke all on function public.agent_edit_pending_property_sale(uuid,text,numeric,date) from public;
grant execute on function public.agent_edit_pending_property_sale(uuid,text,numeric,date) to authenticated;

commit;
