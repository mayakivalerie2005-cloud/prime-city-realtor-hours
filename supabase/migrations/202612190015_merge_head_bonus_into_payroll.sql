-- PRIME CITY: combine Head of Real Estate management bonus with the Head's normal Agent payroll.
begin;

alter table public.payroll_agent_rows
  add column if not exists head_management_score numeric(3,2),
  add column if not exists head_management_bonus_amount numeric(14,2) not null default 0
    check (head_management_bonus_amount between 0 and 500000);

-- Carry existing Head bonus statements into the same weekly payroll rows.
insert into public.payroll_agent_rows
  (week_start,week_end,agent_id,properties_sold,sales_total,commission_rate,commission_total,
   head_management_score,head_management_bonus_amount)
select h.week_start,h.week_end,h.agent_id,0,0,0.05,0,h.performance_score,h.bonus_amount
from public.head_management_payroll_rows h
where not exists (
  select 1 from public.payroll_agent_rows p
  where p.week_start=h.week_start and p.agent_id=h.agent_id
);

update public.payroll_agent_rows p
set head_management_score=h.performance_score,
    head_management_bonus_amount=h.bonus_amount,
    payment_status=case
      when h.bonus_amount=0 and p.payment_status='paid' then 'paid'
      when h.payment_status='paid' and p.payment_status='paid' then 'paid'
      else 'unpaid' end,
    paid_at=case
      when h.bonus_amount=0 and p.payment_status='paid' then p.paid_at
      when h.payment_status='paid' and p.payment_status='paid' then greatest(p.paid_at,h.paid_at)
      else null end,
    paid_by=case
      when h.bonus_amount=0 and p.payment_status='paid' then p.paid_by
      when h.payment_status='paid' and p.payment_status='paid' then coalesce(p.paid_by,h.paid_by)
      else null end
from public.head_management_payroll_rows h
where p.week_start=h.week_start and p.agent_id=h.agent_id;

-- Re-purpose the existing Head bonus generator to update the combined Agent payroll row.
create or replace function public.admin_generate_head_management_payroll()
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  v_today date := (now() at time zone 'Africa/Lagos')::date;
  v_start date;
  v_end date;
  v_count integer := 0;
begin
  if auth.role() is distinct from 'service_role'
     and public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators or payroll service can generate Head management bonuses.';
  end if;
  v_start:=v_today-(extract(isodow from v_today)::integer-1);
  v_end:=v_start+6;

  insert into public.payroll_agent_rows
    (week_start,week_end,agent_id,properties_sold,sales_total,commission_rate,commission_total,
     head_management_score,head_management_bonus_amount)
  select v_start,v_end,a.id,0,0,0.05,0,null,0
  from public.agents a
  where a.rank='Head of Real Estate' and a.active=true and a.deleted_at is null
  on conflict (week_start,agent_id) do nothing;

  with latest_reviews as (
    select distinct on (r.agent_id) r.agent_id,
      (r.staff_supervision+r.department_performance+r.problem_resolution+
       r.record_keeping+r.leadership_professionalism)::numeric/5 as score
    from public.head_management_reviews r
    order by r.agent_id,r.review_date desc,r.created_at desc
  ),
  calculated as (
    select p.id,lr.score,public.head_management_bonus_from_score(lr.score) as bonus
    from public.payroll_agent_rows p
    join public.agents a on a.id=p.agent_id
    left join latest_reviews lr on lr.agent_id=a.id
    where p.week_start=v_start and a.rank='Head of Real Estate'
      and a.active=true and a.deleted_at is null
  )
  update public.payroll_agent_rows p
  set head_management_score=c.score,
      head_management_bonus_amount=c.bonus,
      payment_status=case
        when p.head_management_bonus_amount is distinct from c.bonus
          or p.head_management_score is distinct from c.score then 'unpaid'
        else p.payment_status end,
      paid_at=case
        when p.head_management_bonus_amount is distinct from c.bonus
          or p.head_management_score is distinct from c.score then null
        else p.paid_at end,
      paid_by=case
        when p.head_management_bonus_amount is distinct from c.bonus
          or p.head_management_score is distinct from c.score then null
        else p.paid_by end
  from calculated c where p.id=c.id;
  get diagnostics v_count=row_count;

  return jsonb_build_object('success',true,'week_start',v_start,'week_end',v_end,
    'rows_updated',v_count,'payroll_table','payroll_agent_rows');
end;
$$;

-- A single paid transition sends one DM with commission plus both possible bonus components.
create or replace function public.notify_prime_city_commission_paid()
returns trigger language plpgsql security definer set search_path=public as $$
declare
  v_total numeric(14,2);
begin
  if old.payment_status is distinct from new.payment_status
     and new.payment_status='paid' then
    v_total:=coalesce(new.commission_total,0)+coalesce(new.bonus_amount,0)+
      coalesce(new.head_management_bonus_amount,0);
    perform public.queue_prime_city_agent_notification(
      'commission-paid:'||new.id,
      new.agent_id,
      '💸 **Your PRIME CITY weekly payroll has been marked as paid!**' ||
      E'\nWeek: '||new.week_start||' to '||new.week_end||' (WAT)' ||
      E'\nProperties sold: '||new.properties_sold ||
      E'\nSales total: $'||to_char(new.sales_total,'FM999,999,999,990.00') ||
      E'\n5% commission: $'||to_char(coalesce(new.commission_total,0),'FM999,999,999,990.00') ||
      E'\nAgent performance bonus: $'||to_char(coalesce(new.bonus_amount,0),'FM999,999,999,990.00') ||
      E'\nHead management bonus: $'||to_char(coalesce(new.head_management_bonus_amount,0),'FM999,999,999,990.00') ||
      E'\n**Total paid: $'||to_char(v_total,'FM999,999,999,990.00')||'**' ||
      E'\nPayment recorded: '||to_char(new.paid_at at time zone 'Africa/Lagos','DD Mon YYYY, HH12:MI AM')||' WAT'
    );
  end if;
  return new;
end;
$$;

-- Deleting a Head review recalculates only the unpaid combined Head payroll row.
create or replace function public.admin_delete_head_management_review(p_review_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare
  v_review public.head_management_reviews%rowtype;
  v_latest public.head_management_reviews%rowtype;
  v_score numeric;
  v_bonus numeric;
  v_start date;
begin
  if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators can delete Head management reviews.';
  end if;
  select * into v_review from public.head_management_reviews where id=p_review_id for update;
  if not found then raise exception 'Head management review not found.'; end if;
  delete from public.head_management_reviews where id=p_review_id;
  select * into v_latest from public.head_management_reviews
    where agent_id=v_review.agent_id order by review_date desc,created_at desc limit 1;
  if found then
    v_score:=(v_latest.staff_supervision+v_latest.department_performance+
      v_latest.problem_resolution+v_latest.record_keeping+
      v_latest.leadership_professionalism)::numeric/5;
    v_bonus:=public.head_management_bonus_from_score(v_score);
  else v_score:=null;v_bonus:=0; end if;
  v_start:=(now() at time zone 'Africa/Lagos')::date-
    (extract(isodow from (now() at time zone 'Africa/Lagos')::date)::integer-1);
  update public.payroll_agent_rows
  set head_management_score=v_score,head_management_bonus_amount=v_bonus,
      payment_status=case when head_management_bonus_amount is distinct from v_bonus then 'unpaid' else payment_status end,
      paid_at=case when head_management_bonus_amount is distinct from v_bonus then null else paid_at end,
      paid_by=case when head_management_bonus_amount is distinct from v_bonus then null else paid_by end
  where agent_id=v_review.agent_id and week_start=v_start and payment_status='unpaid';
  insert into public.property_audit_log(actor_user_id,action,details)
  values(auth.uid(),'head_management_review_deleted',
    jsonb_build_object('review_id',v_review.id,'agent_id',v_review.agent_id));
end;
$$;

grant execute on function public.admin_generate_head_management_payroll() to service_role;
commit;
