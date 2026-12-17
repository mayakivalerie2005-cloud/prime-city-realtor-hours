-- PRIME CITY: individual agent commission payment tracking.
begin;

alter table public.payroll_agent_rows
  add column if not exists payment_status text not null default 'unpaid'
    check (payment_status in ('unpaid','paid')),
  add column if not exists paid_at timestamptz,
  add column if not exists paid_by uuid references auth.users(id) on delete set null;

create index if not exists payroll_agent_rows_payment_status_idx
  on public.payroll_agent_rows(payment_status, week_start desc);

alter table public.payroll_agent_rows enable row level security;

drop policy if exists "admins read agent payroll rows" on public.payroll_agent_rows;
create policy "admins read agent payroll rows"
  on public.payroll_agent_rows for select to authenticated
  using (public.current_user_role() = 'admin');

create or replace function public.notify_prime_city_commission_paid()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_agent_name text;
begin
  if old.payment_status is distinct from new.payment_status
     and new.payment_status = 'paid' then
    select name into v_agent_name
    from public.agents
    where id = new.agent_id;

    perform public.queue_prime_city_agent_notification(
      'commission-paid:' || new.id,
      new.agent_id,
      '💸 **Your PRIME CITY commission has been marked as paid!**' ||
      E'\nWeek: ' || new.week_start || ' to ' || new.week_end || ' (WAT)' ||
      E'\nProperties sold: ' || new.properties_sold ||
      E'\nSales total: $' || to_char(new.sales_total, 'FM999,999,999,990.00') ||
      E'\nCommission rate: 5%' ||
      E'\n**Commission paid: $' || to_char(new.commission_total, 'FM999,999,999,990.00') || '**' ||
      E'\nPayment recorded: ' || to_char(new.paid_at at time zone 'Africa/Lagos', 'DD Mon YYYY, HH12:MI AM') || ' WAT'
    );
  end if;
  return new;
end;
$$;

drop trigger if exists prime_city_commission_paid_discord_notification
on public.payroll_agent_rows;

create trigger prime_city_commission_paid_discord_notification
after update of payment_status on public.payroll_agent_rows
for each row
execute function public.notify_prime_city_commission_paid();

create or replace function public.admin_mark_agent_commission_paid(
  p_payroll_row_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row public.payroll_agent_rows%rowtype;
begin
  if public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators can mark commissions as paid.';
  end if;

  update public.payroll_agent_rows
  set payment_status = 'paid',
      paid_at = now(),
      paid_by = auth.uid()
  where id = p_payroll_row_id
    and payment_status = 'unpaid'
  returning * into v_row;

  if not found then
    if exists (
      select 1 from public.payroll_agent_rows
      where id = p_payroll_row_id and payment_status = 'paid'
    ) then
      return jsonb_build_object('success', false, 'already_paid', true,
        'message', 'This commission has already been marked as paid.');
    end if;
    return jsonb_build_object('success', false,
      'message', 'Payroll record not found.');
  end if;

  return jsonb_build_object('success', true, 'payment_status', v_row.payment_status,
    'paid_at', v_row.paid_at);
end;
$$;

grant execute on function public.admin_mark_agent_commission_paid(uuid) to authenticated;

commit;
