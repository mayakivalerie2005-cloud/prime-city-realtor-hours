-- PRIME CITY: weekly Property Manager reviews (Saturday WAT) and admin deletion controls.
begin;

create or replace function public.admin_delete_property_manager_payroll(p_payroll_row_id uuid)
returns void
language plpgsql security definer set search_path=public as $$
declare v_row public.property_manager_payroll_rows%rowtype;
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators can delete Property Manager payroll records.';
 end if;
 select * into v_row from public.property_manager_payroll_rows where id=p_payroll_row_id for update;
 if not found then raise exception 'Property Manager payroll record not found.'; end if;
 delete from public.property_manager_payroll_rows where id=p_payroll_row_id;
 insert into public.property_audit_log(actor_user_id,action,details)
 values(auth.uid(),'property_manager_payroll_deleted',
 jsonb_build_object('payroll_row_id',v_row.id,'agent_id',v_row.agent_id,
 'week_start',v_row.week_start,'week_end',v_row.week_end,
 'base_salary',v_row.base_salary,'bonus_amount',v_row.bonus_amount,
 'payment_status',v_row.payment_status));
end;
$$;

create or replace function public.admin_delete_property_manager_review(p_review_id uuid)
returns void
language plpgsql security definer set search_path=public as $$
declare
 v_review public.property_manager_reviews%rowtype;
 v_latest public.property_manager_reviews%rowtype;
 v_salary numeric;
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
  v_salary:=public.property_manager_salary_from_score((
   v_latest.customer_service+v_latest.issue_resolution+v_latest.record_keeping+
   v_latest.reliability+v_latest.professionalism
  )::numeric/5);
 else
  v_salary:=750000;
 end if;

 update public.property_manager_pay_settings
 set weekly_salary=v_salary,active=true,updated_at=now(),updated_by=auth.uid()
 where agent_id=v_review.agent_id;

 update public.property_manager_payroll_rows
 set base_salary=v_salary
 where agent_id=v_review.agent_id
 and week_start=(now() at time zone 'Africa/Lagos')::date
   - (extract(isodow from (now() at time zone 'Africa/Lagos')::date)::integer-1)
 and payment_status='unpaid';

 insert into public.property_audit_log(actor_user_id,action,details)
 values(auth.uid(),'property_manager_review_deleted',
 jsonb_build_object('review_id',v_review.id,'agent_id',v_review.agent_id,
 'review_date',v_review.review_date,'recalculated_weekly_salary',v_salary));
end;
$$;

revoke all on function public.admin_delete_property_manager_payroll(uuid) from public,anon;
revoke all on function public.admin_delete_property_manager_review(uuid) from public,anon;
grant execute on function public.admin_delete_property_manager_payroll(uuid) to authenticated;
grant execute on function public.admin_delete_property_manager_review(uuid) to authenticated;

-- The performance review cycle is weekly: reviews are entered on Saturday WAT,
-- the day before the Sunday 8 PM WAT payday.
create or replace function public.enforce_property_manager_weekly_review_day()
returns trigger language plpgsql set search_path=public as $$
begin
 if extract(isodow from (now() at time zone 'Africa/Lagos')) <> 6 then
  raise exception 'Property Manager performance reviews are submitted on Saturday WAT, the day before Sunday payday.';
 end if;
 new.review_date := (now() at time zone 'Africa/Lagos')::date;
 return new;
end;
$$;

drop trigger if exists property_manager_review_day_check on public.property_manager_reviews;
create trigger property_manager_review_day_check
before insert on public.property_manager_reviews
for each row execute function public.enforce_property_manager_weekly_review_day();

commit;
