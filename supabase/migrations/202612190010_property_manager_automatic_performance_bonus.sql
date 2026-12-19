-- PRIME CITY: automatic Property Manager performance bonuses.
-- Bonus is earned from the same five-category weekly review used for salary:
-- below 4.0 = 0%; 4.0-4.4 = 5%; 4.5-4.8 = 10%; 5.0 = 15%.
-- Bonuses are calculated by the database and included in unpaid weekly payroll.
begin;

create or replace function public.property_manager_bonus_from_score(
  p_score numeric,
  p_base_salary numeric
) returns numeric
language sql immutable as $$
  select round(coalesce(p_base_salary,0) *
    case
      when p_score >= 5 then 0.15
      when p_score >= 4.5 then 0.10
      when p_score >= 4 then 0.05
      else 0
    end, 2);
$$;

create or replace function public.apply_property_manager_performance_salary()
returns trigger
language plpgsql
security definer
set search_path=public
as $$
declare
  v_average numeric;
  v_salary numeric;
  v_bonus numeric;
  v_week_start date := (now() at time zone 'Africa/Lagos')::date
    - (extract(isodow from (now() at time zone 'Africa/Lagos')::date)::integer - 1);
begin
  v_average := (
    new.customer_service + new.issue_resolution + new.record_keeping
    + new.reliability + new.professionalism
  )::numeric / 5;
  v_salary := public.property_manager_salary_from_score(v_average);
  v_bonus := public.property_manager_bonus_from_score(v_average,v_salary);

  insert into public.property_manager_pay_settings(agent_id,weekly_salary,active,updated_at,updated_by)
  values(new.agent_id,v_salary,true,now(),new.reviewed_by)
  on conflict(agent_id) do update
    set weekly_salary=excluded.weekly_salary,
        active=true,
        updated_at=now(),
        updated_by=excluded.updated_by;

  update public.property_manager_payroll_rows
  set base_salary=v_salary,
      bonus_amount=v_bonus,
      bonus_reason=case when v_bonus>0 then 'Automatic performance bonus ('||to_char(v_average,'FM0.0')||'/5)' else null end
  where agent_id=new.agent_id
    and week_start=v_week_start
    and payment_status='unpaid';

  return new;
end;
$$;

drop trigger if exists property_manager_performance_salary on public.property_manager_reviews;
create trigger property_manager_performance_salary
after insert on public.property_manager_reviews
for each row execute function public.apply_property_manager_performance_salary();

-- Payroll generation also calculates the bonus, so it works whether payroll
-- is generated before or after Saturday's review.
create or replace function public.admin_generate_property_manager_payroll()
returns jsonb
language plpgsql security definer set search_path=public as $$
declare
  v_today date := (now() at time zone 'Africa/Lagos')::date;
  v_start date;
  v_end date;
  v_count integer;
begin
  if auth.role() is distinct from 'service_role'
     and public.current_user_role() is distinct from 'admin' then
    raise exception 'Only administrators or the payroll service can generate Property Manager payroll.';
  end if;
  v_start:=v_today-(extract(isodow from v_today)::integer-1);
  v_end:=v_start+6;

  insert into public.property_manager_payroll_rows
    (week_start,week_end,agent_id,base_salary,bonus_amount,bonus_reason)
  select v_start,v_end,a.id,
    coalesce(s.weekly_salary,750000),
    public.property_manager_bonus_from_score(
      case when r.id is null then null else
        (r.customer_service+r.issue_resolution+r.record_keeping+
         r.reliability+r.professionalism)::numeric/5 end,
      coalesce(s.weekly_salary,750000)
    ),
    case when r.id is not null and
      public.property_manager_bonus_from_score(
        (r.customer_service+r.issue_resolution+r.record_keeping+
         r.reliability+r.professionalism)::numeric/5,
        coalesce(s.weekly_salary,750000)
      )>0
      then 'Automatic performance bonus ('||
        to_char((r.customer_service+r.issue_resolution+r.record_keeping+
         r.reliability+r.professionalism)::numeric/5,'FM0.0')||'/5)'
      else null end
  from public.agents a
  left join public.property_manager_pay_settings s on s.agent_id=a.id and s.active=true
  left join lateral (
    select pmr.*
    from public.property_manager_reviews pmr
    where pmr.agent_id=a.id
    order by pmr.review_date desc,pmr.created_at desc
    limit 1
  ) r on true
  where (a.rank='Property Manager' or coalesce(a.additional_roles,'{}'::text[]) @> array['Property Manager']::text[])
    and a.active=true and a.deleted_at is null
  on conflict(week_start,agent_id) do update
    set base_salary=excluded.base_salary,
        bonus_amount=excluded.bonus_amount,
        bonus_reason=excluded.bonus_reason
    where public.property_manager_payroll_rows.payment_status='unpaid';

  get diagnostics v_count=row_count;
  return jsonb_build_object('success',true,'week_start',v_start,'week_end',v_end,'rows_created',v_count);
end;
$$;

-- Deleting a review recalculates both salary and automatic bonus for this week's
-- unpaid payroll, using the latest remaining review (or the $750,000 starting salary).
create or replace function public.admin_delete_property_manager_review(p_review_id uuid)
returns void
language plpgsql security definer set search_path=public as $$
declare
 v_review public.property_manager_reviews%rowtype;
 v_latest public.property_manager_reviews%rowtype;
 v_salary numeric;
 v_bonus numeric;
 v_average numeric;
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators can delete Property Manager performance reviews.';
 end if;
 select * into v_review from public.property_manager_reviews where id=p_review_id for update;
 if not found then raise exception 'Performance review not found.'; end if;
 delete from public.property_manager_reviews where id=p_review_id;

 select * into v_latest from public.property_manager_reviews
 where agent_id=v_review.agent_id
 order by review_date desc,created_at desc limit 1;

 if found then
  v_average:=(v_latest.customer_service+v_latest.issue_resolution+
    v_latest.record_keeping+v_latest.reliability+v_latest.professionalism)::numeric/5;
  v_salary:=public.property_manager_salary_from_score(v_average);
  v_bonus:=public.property_manager_bonus_from_score(v_average,v_salary);
 else
  v_salary:=750000;
  v_bonus:=0;
 end if;

 update public.property_manager_pay_settings
 set weekly_salary=v_salary,active=true,updated_at=now(),updated_by=auth.uid()
 where agent_id=v_review.agent_id;

 update public.property_manager_payroll_rows
 set base_salary=v_salary,bonus_amount=v_bonus,
     bonus_reason=case when v_bonus>0 then 'Automatic performance bonus ('||to_char(v_average,'FM0.0')||'/5)' else null end
 where agent_id=v_review.agent_id
 and week_start=(now() at time zone 'Africa/Lagos')::date
   - (extract(isodow from (now() at time zone 'Africa/Lagos')::date)::integer-1)
 and payment_status='unpaid';

 insert into public.property_audit_log(actor_user_id,action,details)
 values(auth.uid(),'property_manager_review_deleted',
 jsonb_build_object('review_id',v_review.id,'agent_id',v_review.agent_id,
 'review_date',v_review.review_date,'recalculated_weekly_salary',v_salary,
 'recalculated_automatic_bonus',v_bonus));
end;
$$;

-- Remove the old manual bonus RPC: bonuses are no longer manually authorised.
drop function if exists public.admin_add_property_manager_bonus(uuid,numeric,text);

-- Backfill this week's existing unpaid rows from the latest recorded review.
with latest_reviews as (
 select distinct on (agent_id) *
 from public.property_manager_reviews
 order by agent_id,review_date desc,created_at desc
)
update public.property_manager_payroll_rows p
set base_salary=coalesce(s.weekly_salary,750000),
    bonus_amount=case when r.id is null then 0 else
      public.property_manager_bonus_from_score(
        (r.customer_service+r.issue_resolution+r.record_keeping+
         r.reliability+r.professionalism)::numeric/5,
        coalesce(s.weekly_salary,750000)
      ) end,
    bonus_reason=case when r.id is not null and
      public.property_manager_bonus_from_score(
        (r.customer_service+r.issue_resolution+r.record_keeping+
         r.reliability+r.professionalism)::numeric/5,
        coalesce(s.weekly_salary,750000)
      )>0 then 'Automatic performance bonus ('||
        to_char((r.customer_service+r.issue_resolution+r.record_keeping+
         r.reliability+r.professionalism)::numeric/5,'FM0.0')||'/5)' else null end
from public.property_manager_pay_settings s
left join latest_reviews r on r.agent_id=s.agent_id
where p.agent_id=s.agent_id
  and p.payment_status='unpaid';

commit;
