-- PRIME CITY: merge Estate Agent performance bonuses into the existing weekly agent payroll.
-- Commission and performance bonus now share one payroll row and one payment status.
begin;

alter table public.payroll_agent_rows
  add column if not exists performance_score numeric(3,2),
  add column if not exists bonus_amount numeric(14,2) not null default 0
    check (bonus_amount between 0 and 250000);

-- Bring any already-generated bonus statements into the matching agent payroll rows.
insert into public.payroll_agent_rows
  (week_start,week_end,agent_id,properties_sold,sales_total,commission_rate,commission_total,
   performance_score,bonus_amount)
select b.week_start,b.week_end,b.agent_id,0,0,0.05,0,b.performance_score,b.bonus_amount
from public.agent_bonus_payroll_rows b
where not exists (
  select 1 from public.payroll_agent_rows p
  where p.week_start=b.week_start and p.agent_id=b.agent_id
);

update public.payroll_agent_rows p
set performance_score=b.performance_score,
    bonus_amount=b.bonus_amount,
    payment_status=case
      when b.bonus_amount=0 and p.payment_status='paid' then 'paid'
      when b.payment_status='paid' and p.payment_status='paid' then 'paid'
      else 'unpaid' end,
    paid_at=case
      when b.bonus_amount=0 and p.payment_status='paid' then p.paid_at
      when b.payment_status='paid' and p.payment_status='paid' then greatest(p.paid_at,b.paid_at)
      else null end,
    paid_by=case
      when b.bonus_amount=0 and p.payment_status='paid' then p.paid_by
      when b.payment_status='paid' and p.payment_status='paid' then coalesce(p.paid_by,b.paid_by)
      else null end
from public.agent_bonus_payroll_rows b
where p.week_start=b.week_start and p.agent_id=b.agent_id;

create or replace function public.admin_generate_agent_bonus_payroll()
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  v_today date := (now() at time zone 'Africa/Lagos')::date;
  v_start date;
  v_end date;
  v_count integer := 0;
begin
  if auth.role() is distinct from 'service_role'
     and public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators or payroll service can generate Agent bonuses.';
  end if;
  v_start:=v_today-(extract(isodow from v_today)::integer-1);
  v_end:=v_start+6;

  insert into public.payroll_agent_rows
    (week_start,week_end,agent_id,properties_sold,sales_total,commission_rate,commission_total,
     performance_score,bonus_amount)
  select v_start,v_end,a.id,0,0,0.05,0,null,0
  from public.agents a
  where a.rank in ('Junior Estate Agent','Estate Agent','Senior Estate Agent')
    and a.active=true and a.deleted_at is null
  on conflict (week_start,agent_id) do nothing;

  with latest_reviews as (
    select distinct on (r.agent_id) r.agent_id,
      (r.customer_service+r.issue_resolution+r.record_keeping+r.reliability+r.professionalism)::numeric/5 as score
    from public.agent_bonus_reviews r
    order by r.agent_id,r.review_date desc,r.created_at desc
  ),
  calculated as (
    select p.id,
      lr.score,
      public.agent_bonus_from_score(lr.score) as bonus
    from public.payroll_agent_rows p
    join public.agents a on a.id=p.agent_id
    left join latest_reviews lr on lr.agent_id=a.id
    where p.week_start=v_start
      and a.rank in ('Junior Estate Agent','Estate Agent','Senior Estate Agent')
      and a.active=true and a.deleted_at is null
  )
  update public.payroll_agent_rows p
  set performance_score=c.score,
      bonus_amount=c.bonus,
      payment_status=case
        when p.bonus_amount is distinct from c.bonus
          or p.performance_score is distinct from c.score then 'unpaid'
        else p.payment_status end,
      paid_at=case
        when p.bonus_amount is distinct from c.bonus
          or p.performance_score is distinct from c.score then null
        else p.paid_at end,
      paid_by=case
        when p.bonus_amount is distinct from c.bonus
          or p.performance_score is distinct from c.score then null
        else p.paid_by end
  from calculated c
  where p.id=c.id;
  get diagnostics v_count=row_count;

  return jsonb_build_object('success',true,'week_start',v_start,'week_end',v_end,
    'rows_updated',v_count,'payroll_table','payroll_agent_rows');
end;
$$;

create or replace function public.notify_prime_city_commission_paid()
returns trigger language plpgsql security definer set search_path=public as $$
declare
  v_agent_name text;
  v_total numeric(14,2);
begin
  if old.payment_status is distinct from new.payment_status
     and new.payment_status='paid' then
    select name into v_agent_name from public.agents where id=new.agent_id;
    v_total:=coalesce(new.commission_total,0)+coalesce(new.bonus_amount,0);
    perform public.queue_prime_city_agent_notification(
      'commission-paid:'||new.id,
      new.agent_id,
      '💸 **Your PRIME CITY weekly payroll has been marked as paid!**' ||
      E'\nWeek: '||new.week_start||' to '||new.week_end||' (WAT)' ||
      E'\nProperties sold: '||new.properties_sold ||
      E'\nSales total: $'||to_char(new.sales_total,'FM999,999,999,990.00') ||
      E'\n5% commission: $'||to_char(coalesce(new.commission_total,0),'FM999,999,999,990.00') ||
      E'\nPerformance bonus: $'||to_char(coalesce(new.bonus_amount,0),'FM999,999,999,990.00') ||
      E'\n**Total paid: $'||to_char(v_total,'FM999,999,999,990.00')||'**' ||
      E'\nPayment recorded: '||to_char(new.paid_at at time zone 'Africa/Lagos','DD Mon YYYY, HH12:MI AM')||' WAT'
    );
  end if;
  return new;
end;
$$;

-- Keep the legacy bonus table/functions available for historical audit, but revoke its
-- separate payment workflow from normal portal use. All new payments use agent payroll.
 
-- Deleting a review recalculates the unpaid combined Agent payroll statement.
create or replace function public.admin_delete_agent_bonus_review(p_review_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare
  v_review public.agent_bonus_reviews%rowtype;
  v_latest public.agent_bonus_reviews%rowtype;
  v_score numeric;
  v_bonus numeric;
  v_start date;
begin
  if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators can delete Agent performance reviews.';
  end if;
  select * into v_review from public.agent_bonus_reviews where id=p_review_id for update;
  if not found then raise exception 'Agent bonus review not found.'; end if;
  delete from public.agent_bonus_reviews where id=p_review_id;

  select * into v_latest from public.agent_bonus_reviews
  where agent_id=v_review.agent_id
  order by review_date desc,created_at desc limit 1;
  if found then
    v_score:=(v_latest.customer_service+v_latest.issue_resolution+v_latest.record_keeping+
      v_latest.reliability+v_latest.professionalism)::numeric/5;
    v_bonus:=public.agent_bonus_from_score(v_score);
  else
    v_score:=null;v_bonus:=0;
  end if;

  v_start:=(now() at time zone 'Africa/Lagos')::date-
    (extract(isodow from (now() at time zone 'Africa/Lagos')::date)::integer-1);

  update public.payroll_agent_rows
  set performance_score=v_score,bonus_amount=v_bonus,
      payment_status=case when bonus_amount is distinct from v_bonus then 'unpaid' else payment_status end,
      paid_at=case when bonus_amount is distinct from v_bonus then null else paid_at end,
      paid_by=case when bonus_amount is distinct from v_bonus then null else paid_by end
  where agent_id=v_review.agent_id and week_start=v_start and payment_status='unpaid';

  insert into public.property_audit_log(actor_user_id,action,details)
  values(auth.uid(),'agent_bonus_review_deleted',
    jsonb_build_object('review_id',v_review.id,'agent_id',v_review.agent_id));
end;
$$;

grant execute on function public.admin_delete_agent_bonus_review(uuid) to authenticated;
grant execute on function public.admin_generate_agent_bonus_payroll() to service_role;

commit;
