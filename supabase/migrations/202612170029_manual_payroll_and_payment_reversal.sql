-- PRIME CITY: manual current-week payroll generation and payment reversal.
begin;
create or replace function public.admin_generate_current_week_payroll()
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_today date := (now() at time zone 'Africa/Lagos')::date;
  v_week_start date;
  v_week_end date;
  v_total_properties integer := 0;
  v_total_sales numeric(14,2) := 0;
  v_total_commission numeric(14,2) := 0;
  v_breakdown jsonb := '[]'::jsonb;
begin
  if public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators can generate payroll.';
  end if;
  v_week_start := v_today - (extract(isodow from v_today)::integer - 1);
  v_week_end := v_week_start + 6;
  perform pg_advisory_xact_lock(hashtext('prime-city-payroll:' || v_week_start::text));
  if exists (select 1 from public.payroll_runs where week_start = v_week_start) then
    return jsonb_build_object('success', false, 'already_exists', true,
      'week_start', v_week_start, 'message', 'Payroll for this week has already been generated.');
  end if;
  with agent_totals as (
    select s.agent_id, count(*)::integer as properties_sold,
      coalesce(sum(s.amount),0)::numeric(14,2) as sales_total,
      round(coalesce(sum(s.amount),0) * 0.05, 2)::numeric(14,2) as commission_total
    from public.sales s
    where s.status = 'sold' and s.sold_at >= v_week_start and s.sold_at <= v_today
    group by s.agent_id
  )
  select coalesce(sum(t.properties_sold),0)::integer,
    coalesce(sum(t.sales_total),0)::numeric(14,2),
    coalesce(sum(t.commission_total),0)::numeric(14,2),
    coalesce(jsonb_agg(jsonb_build_object('agent', a.name, 'agent_id', t.agent_id,
      'sales_total', t.sales_total, 'properties_sold', t.properties_sold,
      'commission_total', t.commission_total) order by a.name), '[]'::jsonb)
  into v_total_properties, v_total_sales, v_total_commission, v_breakdown
  from agent_totals t join public.agents a on a.id = t.agent_id;
  insert into public.payroll_agent_rows (
    week_start, week_end, agent_id, properties_sold, sales_total, commission_rate, commission_total
  )
  select v_week_start, v_week_end, s.agent_id, count(*)::integer,
    sum(s.amount)::numeric(14,2), 0.05, round(sum(s.amount) * 0.05, 2)::numeric(14,2)
  from public.sales s
  where s.status = 'sold' and s.sold_at >= v_week_start and s.sold_at <= v_today
  group by s.agent_id;
  insert into public.payroll_runs (
    week_start, week_end, properties_sold, sales_total, commission_rate, commission_total, breakdown
  ) values (v_week_start, v_week_end, v_total_properties, v_total_sales, 0.05,
    v_total_commission, v_breakdown);
  return jsonb_build_object('success', true, 'already_exists', false,
    'week_start', v_week_start, 'week_end', v_week_end,
    'properties_sold', v_total_properties, 'sales_total', v_total_sales,
    'commission_total', v_total_commission,
    'message', 'Current-week payroll history generated successfully.');
end;
$$;
grant execute on function public.admin_generate_current_week_payroll() to authenticated;

create or replace function public.admin_mark_agent_commission_unpaid(p_payroll_row_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_row public.payroll_agent_rows%rowtype;
begin
  if public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators can change commission payment status.';
  end if;
  update public.payroll_agent_rows
  set payment_status = 'unpaid', paid_at = null, paid_by = null
  where id = p_payroll_row_id and payment_status = 'paid'
  returning * into v_row;
  if not found then
    if exists (select 1 from public.payroll_agent_rows where id = p_payroll_row_id and payment_status = 'unpaid') then
      return jsonb_build_object('success', false, 'already_unpaid', true,
        'message', 'This commission is already marked as unpaid.');
    end if;
    return jsonb_build_object('success', false, 'message', 'Payroll record not found.');
  end if;
  return jsonb_build_object('success', true, 'payment_status', v_row.payment_status);
end;
$$;
grant execute on function public.admin_mark_agent_commission_unpaid(uuid) to authenticated;
commit;
