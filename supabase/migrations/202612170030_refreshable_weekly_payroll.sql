-- PRIME CITY: refreshable weekly payroll with Sunday finalisation.
begin;

alter table public.payroll_runs
  add column if not exists discord_report_sent_at timestamptz;

create or replace function public.admin_refresh_weekly_payroll(
  p_week_start date,
  p_week_end date,
  p_through_date date
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_properties integer := 0;
  v_sales numeric(14,2) := 0;
  v_commission numeric(14,2) := 0;
  v_breakdown jsonb := '[]'::jsonb;
  v_run_id uuid;
begin
  if auth.role() is distinct from 'service_role'
     and public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators or the payroll service can refresh payroll.';
  end if;
  if p_week_start is null or p_week_end <> p_week_start + 6
     or p_through_date < p_week_start or p_through_date > p_week_end then
    raise exception 'Invalid payroll week or calculation date.';
  end if;

  perform pg_advisory_xact_lock(hashtext('prime-city-payroll:' || p_week_start::text));

  with totals as (
    select s.agent_id, count(*)::integer as properties_sold,
      coalesce(sum(s.amount),0)::numeric(14,2) as sales_total,
      round(coalesce(sum(s.amount),0) * 0.05,2)::numeric(14,2) as commission_total
    from public.sales s
    where s.status='sold' and s.sold_at >= p_week_start and s.sold_at <= p_through_date
    group by s.agent_id
  )
  select coalesce(sum(t.properties_sold),0)::integer,
    coalesce(sum(t.sales_total),0)::numeric(14,2),
    coalesce(sum(t.commission_total),0)::numeric(14,2),
    coalesce(jsonb_agg(jsonb_build_object(
      'agent',a.name,'agent_id',t.agent_id,'properties_sold',t.properties_sold,
      'sales_total',t.sales_total,'commission_total',t.commission_total
    ) order by a.name),'[]'::jsonb)
  into v_properties,v_sales,v_commission,v_breakdown
  from totals t join public.agents a on a.id=t.agent_id;

  -- Refresh existing agent rows without changing paid/unpaid status or payment audit fields.
  with totals as (
    select s.agent_id,count(*)::integer as properties_sold,
      sum(s.amount)::numeric(14,2) as sales_total,
      round(sum(s.amount)*0.05,2)::numeric(14,2) as commission_total
    from public.sales s
    where s.status='sold' and s.sold_at >= p_week_start and s.sold_at <= p_through_date
    group by s.agent_id
  )
  update public.payroll_agent_rows r
  set week_end=p_week_end,
      payment_status=case
        when r.properties_sold is distinct from t.properties_sold
          or r.sales_total is distinct from t.sales_total
          or r.commission_total is distinct from t.commission_total
        then 'unpaid' else r.payment_status end,
      paid_at=case
        when r.properties_sold is distinct from t.properties_sold
          or r.sales_total is distinct from t.sales_total
          or r.commission_total is distinct from t.commission_total
        then null else r.paid_at end,
      paid_by=case
        when r.properties_sold is distinct from t.properties_sold
          or r.sales_total is distinct from t.sales_total
          or r.commission_total is distinct from t.commission_total
        then null else r.paid_by end,
      properties_sold=t.properties_sold,sales_total=t.sales_total,
      commission_rate=0.05,commission_total=t.commission_total
  from totals t
  where r.week_start=p_week_start and r.agent_id=t.agent_id;

  -- Add rows for agents who have sales but no row yet.
  insert into public.payroll_agent_rows
    (week_start,week_end,agent_id,properties_sold,sales_total,commission_rate,commission_total)
  select p_week_start,p_week_end,t.agent_id,t.properties_sold,t.sales_total,0.05,t.commission_total
  from (
    select s.agent_id,count(*)::integer as properties_sold,
      sum(s.amount)::numeric(14,2) as sales_total,
      round(sum(s.amount)*0.05,2)::numeric(14,2) as commission_total
    from public.sales s
    where s.status='sold' and s.sold_at >= p_week_start and s.sold_at <= p_through_date
    group by s.agent_id
  ) t
  where not exists (
    select 1 from public.payroll_agent_rows r
    where r.week_start=p_week_start and r.agent_id=t.agent_id
  );

  select id into v_run_id from public.payroll_runs where week_start=p_week_start
  order by created_at desc limit 1 for update;

  if v_run_id is null then
    insert into public.payroll_runs
      (week_start,week_end,properties_sold,sales_total,commission_rate,commission_total,breakdown)
    values (p_week_start,p_week_end,v_properties,v_sales,0.05,v_commission,v_breakdown)
    returning id into v_run_id;
  else
    update public.payroll_runs
    set week_end=p_week_end,properties_sold=v_properties,sales_total=v_sales,
        commission_rate=0.05,commission_total=v_commission,breakdown=v_breakdown
    where id=v_run_id;
  end if;

  return jsonb_build_object('success',true,'week_start',p_week_start,'week_end',p_week_end,
    'through_date',p_through_date,'properties_sold',v_properties,'sales_total',v_sales,
    'commission_total',v_commission,'breakdown',v_breakdown,'payroll_run_id',v_run_id);
end;
$$;

grant execute on function public.admin_refresh_weekly_payroll(date,date,date) to authenticated, service_role;

create or replace function public.admin_generate_current_week_payroll()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today date := (now() at time zone 'Africa/Lagos')::date;
  v_week_start date;
  v_week_end date;
begin
  if public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators can generate payroll.';
  end if;
  v_week_start := v_today - (extract(isodow from v_today)::integer - 1);
  v_week_end := v_week_start + 6;
  return public.admin_refresh_weekly_payroll(v_week_start,v_week_end,v_today);
end;
$$;
grant execute on function public.admin_generate_current_week_payroll() to authenticated;

commit;
