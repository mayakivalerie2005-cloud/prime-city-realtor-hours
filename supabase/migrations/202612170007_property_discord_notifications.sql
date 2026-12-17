-- PRIME CITY Property & Tax: Discord reminder outbox.
-- Discord delivery runs in a server-side Edge Function; bot credentials never enter the portal.

begin;

alter table public.properties
  add column if not exists assigned_agent_id uuid references public.agents(id);

create table if not exists public.property_discord_notifications (
  id uuid primary key default gen_random_uuid(),
  event_key text not null,
  recipient_discord_id text not null,
  recipient_type text not null check (recipient_type in ('owner','agent','staff','management')),
  property_id uuid references public.properties(id) on delete restrict,
  obligation_id uuid references public.property_tax_obligations(id) on delete restrict,
  payment_id uuid references public.property_tax_payments(id) on delete restrict,
  message_content text not null,
  status text not null default 'pending' check (status in ('pending','sent','failed')),
  attempts integer not null default 0,
  last_error text,
  sent_at timestamptz,
  created_at timestamptz not null default now(),
  unique(event_key,recipient_discord_id)
);

create index if not exists property_discord_notifications_pending_idx
  on public.property_discord_notifications(status,created_at);

grant select, insert, update on public.property_discord_notifications to service_role;

alter table public.property_discord_notifications enable row level security;
drop policy if exists "property notifications management read" on public.property_discord_notifications;
create policy "property notifications management read"
  on public.property_discord_notifications for select to authenticated
  using (public.current_user_role()='admin'
    or public.current_staff_role() in ('Head of Real Estate','Senior Estate Agent'));

-- Queue daily due-date and overdue reminders. Safe to call repeatedly; unique event keys prevent duplicates.
create or replace function public.enqueue_property_tax_reminders(p_as_of date default (now() at time zone 'Africa/Lagos')::date)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row record;
  v_count integer := 0;
  v_added integer;
  v_event text;
  v_message text;
  v_owner_id text;
  v_agent_id text;
  v_manager record;
begin
  for v_row in
    select o.id as obligation_id,o.due_date,o.amount_due,p.id as property_id,
           p.property_ref,p.owner_ic_name,p.owner_discord_id,p.assigned_agent_id
    from public.property_tax_obligations o
    join public.properties p on p.id=o.property_id
    where p.status='active' and o.status in ('due','overdue')
      and (o.due_date=p_as_of+2 or o.due_date=p_as_of or o.due_date<p_as_of)
  loop
    v_owner_id := nullif(trim(coalesce(v_row.owner_discord_id,'')),'');
    select nullif(trim(coalesce(a.discord_user_id,'')),'') into v_agent_id
      from public.agents a where a.id=v_row.assigned_agent_id and a.active=true;

    if v_row.due_date=p_as_of+2 then
      v_event := 'tax_due_2d:'||v_row.obligation_id::text;
      v_message := 'PRIME CITY TAX REMINDER: Tax for property '||v_row.property_ref||
        ' is due in 2 days ('||v_row.due_date::text||'). Amount due: $'||to_char(v_row.amount_due,'FM999,999,999,990.00')||'.';
    elsif v_row.due_date=p_as_of then
      v_event := 'tax_due_today:'||v_row.obligation_id::text;
      v_message := 'PRIME CITY TAX DUE TODAY: Tax for property '||v_row.property_ref||
        ' is due today. Amount due: $'||to_char(v_row.amount_due,'FM999,999,999,990.00')||'.';
    else
      v_event := 'tax_overdue:'||v_row.obligation_id::text||':'||p_as_of::text;
      v_message := 'PRIME CITY OVERDUE TAX NOTICE: Tax for property '||v_row.property_ref||
        ' is overdue. Outstanding amount: $'||to_char(v_row.amount_due,'FM999,999,999,990.00')||'. Please contact PRIME CITY Real Estate.';
    end if;

    if v_owner_id is not null then
      insert into public.property_discord_notifications(event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content)
      values(v_event,v_owner_id,'owner',v_row.property_id,v_row.obligation_id,v_message)
      on conflict(event_key,recipient_discord_id) do nothing;
      get diagnostics v_added = row_count; v_count := v_count + v_added;
    end if;

    if v_agent_id is not null then
      insert into public.property_discord_notifications(event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content)
      values(v_event,v_agent_id,'agent',v_row.property_id,v_row.obligation_id,v_message)
      on conflict(event_key,recipient_discord_id) do nothing;
      get diagnostics v_added = row_count; v_count := v_count + v_added;
    end if;

    if v_row.due_date<p_as_of then
      for v_manager in
        select distinct a.discord_user_id as discord_id,
          case when pr.staff_role in ('Head of Real Estate','Senior Estate Agent') then 'management' else 'staff' end as kind
        from public.profiles pr
        join public.agents a on a.id=pr.agent_id
        where pr.staff_role in ('Head of Real Estate','Senior Estate Agent')
           or pr.role in ('admin','agent')
      loop
        if nullif(trim(coalesce(v_manager.discord_id,'')),'') is not null then
          insert into public.property_discord_notifications(event_key,recipient_discord_id,recipient_type,property_id,obligation_id,message_content)
          values(v_event,v_manager.discord_id,v_manager.kind,v_row.property_id,v_row.obligation_id,v_message)
          on conflict(event_key,recipient_discord_id) do nothing;
          get diagnostics v_added = row_count; v_count := v_count + v_added;
        end if;
      end loop;
    end if;
  end loop;

  return v_count;
end;
$$;

-- Payment approvals notify owner and assigned agent. Called inside the same approval transaction.
create or replace function public.enqueue_property_payment_approved(p_payment_id uuid)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v record;
  v_count integer := 0;
  v_added integer := 0;
begin
  select pay.id as payment_id,o.id as obligation_id,o.due_date,p.id as property_id,
         p.property_ref,p.owner_discord_id,p.assigned_agent_id,pay.amount_received
  into v
  from public.property_tax_payments pay
  join public.property_tax_obligations o on o.id=pay.obligation_id
  join public.properties p on p.id=o.property_id
  where pay.id=p_payment_id and pay.status='approved';

  if not found then return 0; end if;

  if nullif(trim(coalesce(v.owner_discord_id,'')),'') is not null then
    insert into public.property_discord_notifications(event_key,recipient_discord_id,recipient_type,property_id,obligation_id,payment_id,message_content)
    values('payment_approved:'||v.payment_id::text,v.owner_discord_id,'owner',v.property_id,v.obligation_id,v.payment_id,
      'PRIME CITY PAYMENT CONFIRMED: Your tax payment of $'||to_char(v.amount_received,'FM999,999,999,990.00')||
      ' for property '||v.property_ref||' has been approved.')
    on conflict(event_key,recipient_discord_id) do nothing;
    get diagnostics v_count = row_count;
  end if;

  insert into public.property_discord_notifications(event_key,recipient_discord_id,recipient_type,property_id,obligation_id,payment_id,message_content)
  select 'payment_approved:'||v.payment_id::text,a.discord_user_id,'agent',v.property_id,v.obligation_id,v.payment_id,
      'PRIME CITY PAYMENT APPROVED: A tax payment of $'||to_char(v.amount_received,'FM999,999,999,990.00')||
      ' for property '||v.property_ref||' has been approved.'
  from public.agents a
  where a.id=v.assigned_agent_id and a.active=true and nullif(trim(coalesce(a.discord_user_id,'')),'') is not null
  on conflict(event_key,recipient_discord_id) do nothing;
  get diagnostics v_added = row_count;
  v_count := v_count + v_added;

  return v_count;
end;
$$;

-- Wrap the existing payment-review RPC so an approved payment queues its DMs.
create or replace function public.review_property_tax_payment(
  p_payment_id uuid,p_approve boolean,p_reason text default null
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_payment public.property_tax_payments%rowtype;
  v_obligation public.property_tax_obligations%rowtype;
  v_paid numeric(14,2);
  v_pending boolean;
begin
  if auth.uid() is null or public.current_staff_role() not in ('Head of Real Estate','Senior Estate Agent') then
    raise exception 'Only Head of Real Estate or Senior Estate Agent can approve payments';
  end if;
  select * into v_payment from public.property_tax_payments where id=p_payment_id for update;
  if not found or v_payment.status <> 'pending_approval' then raise exception 'Payment is not awaiting review'; end if;
  if v_payment.submitted_by=auth.uid() then raise exception 'You cannot approve your own payment submission'; end if;
  select * into v_obligation from public.property_tax_obligations where id=v_payment.obligation_id for update;

  if p_approve then
    update public.property_tax_payments set status='approved',reviewed_by=auth.uid(),reviewed_at=now(),rejection_reason=null
    where id=p_payment_id;
  else
    update public.property_tax_payments set status='rejected',reviewed_by=auth.uid(),reviewed_at=now(),
      rejection_reason=nullif(trim(coalesce(p_reason,'')),'') where id=p_payment_id;
  end if;

  select coalesce(sum(amount_received),0) into v_paid from public.property_tax_payments
    where obligation_id=v_payment.obligation_id and status='approved';
  select exists(select 1 from public.property_tax_payments
    where obligation_id=v_payment.obligation_id and status='pending_approval') into v_pending;

  update public.property_tax_obligations set status=case
    when v_paid>=amount_due then 'paid'
    when v_pending then 'payment_pending_approval'
    when due_date<(now() at time zone 'Africa/Lagos')::date then 'overdue'
    else 'due' end
  where id=v_payment.obligation_id;

  insert into public.property_audit_log(actor_user_id,obligation_id,payment_id,action,details)
  values(auth.uid(),v_payment.obligation_id,p_payment_id,
    case when p_approve then 'payment_approved' else 'payment_rejected' end,
    jsonb_build_object('reason',nullif(trim(coalesce(p_reason,'')),''),'amount',v_payment.amount_received));

  if p_approve then perform public.enqueue_property_payment_approved(p_payment_id); end if;
end;
$$;

revoke all on function public.enqueue_property_tax_reminders(date) from public,anon,authenticated;
revoke all on function public.enqueue_property_payment_approved(uuid) from public,anon,authenticated;
grant execute on function public.enqueue_property_tax_reminders(date) to service_role;
grant execute on function public.enqueue_property_payment_approved(uuid) to service_role;
revoke all on function public.review_property_tax_payment(uuid,boolean,text) from public;
grant execute on function public.review_property_tax_payment(uuid,boolean,text) to authenticated;

commit;
