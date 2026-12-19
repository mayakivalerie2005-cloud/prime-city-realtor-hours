-- PRIME CITY: administrator-only deletion of an individual agent commission statement.
-- The company-wide payroll_runs summary is intentionally not modified.
begin;

create or replace function public.admin_delete_agent_commission_row(
  p_payroll_row_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row public.payroll_agent_rows%rowtype;
  v_agent_name text;
begin
  if public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators can delete individual commission records.';
  end if;

  select a.name into v_agent_name
  from public.payroll_agent_rows r
  join public.agents a on a.id = r.agent_id
  where r.id = p_payroll_row_id;

  delete from public.payroll_agent_rows
  where id = p_payroll_row_id
  returning * into v_row;

  if not found then
    return jsonb_build_object(
      'success', false,
      'message', 'Individual commission record not found.'
    );
  end if;

  return jsonb_build_object(
    'success', true,
    'agent_name', coalesce(v_agent_name, 'Agent'),
    'week_start', v_row.week_start,
    'week_end', v_row.week_end,
    'payment_status', v_row.payment_status
  );
end;
$$;

revoke all on function public.admin_delete_agent_commission_row(uuid) from public;
grant execute on function public.admin_delete_agent_commission_row(uuid) to authenticated;

commit;
