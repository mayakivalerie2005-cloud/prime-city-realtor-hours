-- PRIME CITY: Head of Real Estate weekly management performance bonus.
-- Personal property sales remain eligible for the existing 5% sales commission.
-- This separate bonus rewards department leadership only; no commission is shared.
begin;

create table if not exists public.head_management_reviews (
  id uuid primary key default gen_random_uuid(),
  agent_id uuid not null references public.agents(id) on delete cascade,
  review_date date not null default (now() at time zone 'Africa/Lagos')::date,
  staff_supervision integer not null check(staff_supervision between 1 and 5),
  department_performance integer not null check(department_performance between 1 and 5),
  problem_resolution integer not null check(problem_resolution between 1 and 5),
  record_keeping integer not null check(record_keeping between 1 and 5),
  leadership_professionalism integer not null check(leadership_professionalism between 1 and 5),
  strengths text,
  improvements text,
  management_notes text,
  reviewed_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists head_management_reviews_agent_date_idx
  on public.head_management_reviews(agent_id,review_date desc,created_at desc);

create table if not exists public.head_management_payroll_rows (
  id uuid primary key default gen_random_uuid(),
  week_start date not null,
  week_end date not null,
  agent_id uuid not null references public.agents(id) on delete restrict,
  performance_score numeric(3,2),
  bonus_amount numeric(14,2) not null default 0 check(bonus_amount between 0 and 500000),
  bonus_reason text,
  payment_status text not null default 'unpaid' check(payment_status in ('unpaid','paid')),
  paid_at timestamptz,
  paid_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  unique(week_start,agent_id),
  check(week_end=week_start+6)
);
create index if not exists head_management_payroll_week_idx
  on public.head_management_payroll_rows(week_start desc,payment_status);

alter table public.head_management_reviews enable row level security;
alter table public.head_management_payroll_rows enable row level security;
drop policy if exists "admins manage Head management reviews" on public.head_management_reviews;
create policy "admins manage Head management reviews"
 on public.head_management_reviews for all to authenticated
 using(public.current_user_role()='admin')
 with check(public.current_user_role()='admin');
drop policy if exists "admins and Head read management payroll" on public.head_management_payroll_rows;
create policy "admins and Head read management payroll"
 on public.head_management_payroll_rows for select to authenticated
 using(public.current_user_role()='admin' or agent_id=public.current_agent_id());
grant select on public.head_management_reviews,public.head_management_payroll_rows to authenticated;
revoke insert,update,delete on public.head_management_reviews from anon,authenticated;
revoke insert,update,delete on public.head_management_payroll_rows from anon,authenticated;

create or replace function public.head_management_bonus_from_score(p_score numeric)
returns numeric language sql immutable as $$
 select case
  when p_score is null or p_score<3 then 0
  when p_score<3.5 then 100000
  when p_score<4 then 200000
  when p_score<4.5 then 300000
  when p_score<5 then 400000
  else 500000
 end::numeric;
$$;

create or replace function public.admin_submit_head_management_review(
 p_agent_id uuid,p_staff_supervision integer,p_department_performance integer,
 p_problem_resolution integer,p_record_keeping integer,p_leadership_professionalism integer,
 p_strengths text default null,p_improvements text default null,p_management_notes text default null
) returns uuid language plpgsql security definer set search_path=public as $$
declare v_id uuid;
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators can submit Head of Real Estate performance reviews.';
 end if;
 if extract(isodow from (now() at time zone 'Africa/Lagos'))<>6 then
  raise exception 'Head of Real Estate performance reviews are submitted on Saturday WAT.';
 end if;
 if not exists(select 1 from public.agents where id=p_agent_id and rank='Head of Real Estate' and active=true and deleted_at is null) then
  raise exception 'Select the active Head of Real Estate.';
 end if;
 insert into public.head_management_reviews(
  agent_id,review_date,staff_supervision,department_performance,problem_resolution,
  record_keeping,leadership_professionalism,strengths,improvements,management_notes,reviewed_by
 ) values(
  p_agent_id,(now() at time zone 'Africa/Lagos')::date,p_staff_supervision,p_department_performance,
  p_problem_resolution,p_record_keeping,p_leadership_professionalism,
  nullif(trim(coalesce(p_strengths,'')),''),nullif(trim(coalesce(p_improvements,'')), ''),
  nullif(trim(coalesce(p_management_notes,'')),''),auth.uid()
 ) returning id into v_id;
 return v_id;
end;
$$;

create or replace function public.admin_generate_head_management_payroll()
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_today date := (now() at time zone 'Africa/Lagos')::date;
 v_start date; v_end date; v_count integer;
begin
 if auth.role() is distinct from 'service_role' and public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators or payroll service can generate Head management bonuses.';
 end if;
 v_start:=v_today-(extract(isodow from v_today)::integer-1); v_end:=v_start+6;
 insert into public.head_management_payroll_rows(week_start,week_end,agent_id,performance_score,bonus_amount,bonus_reason)
 select v_start,v_end,a.id,
  case when r.id is null then null else
   (r.staff_supervision+r.department_performance+r.problem_resolution+r.record_keeping+r.leadership_professionalism)::numeric/5 end,
  public.head_management_bonus_from_score(case when r.id is null then null else
   (r.staff_supervision+r.department_performance+r.problem_resolution+r.record_keeping+r.leadership_professionalism)::numeric/5 end),
  case when r.id is null then 'Awaiting first management review' else
   'Management performance bonus ('||to_char((r.staff_supervision+r.department_performance+r.problem_resolution+r.record_keeping+r.leadership_professionalism)::numeric/5,'FM0.00')||'/5)' end
 from public.agents a
 left join lateral(select hm.* from public.head_management_reviews hm where hm.agent_id=a.id
  order by hm.review_date desc,hm.created_at desc limit 1) r on true
 where a.rank='Head of Real Estate' and a.active=true and a.deleted_at is null
 on conflict(week_start,agent_id) do update set
  performance_score=excluded.performance_score,bonus_amount=excluded.bonus_amount,
  bonus_reason=excluded.bonus_reason
 where public.head_management_payroll_rows.payment_status='unpaid';
 get diagnostics v_count=row_count;
 return jsonb_build_object('success',true,'week_start',v_start,'week_end',v_end,'rows_created',v_count);
end;
$$;

create or replace function public.admin_mark_head_management_paid(p_payroll_row_id uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators can mark Head management bonuses as paid.';
 end if;
 update public.head_management_payroll_rows set payment_status='paid',paid_at=now(),paid_by=auth.uid()
 where id=p_payroll_row_id and payment_status='unpaid';
 if not found then raise exception 'Unpaid Head management bonus record not found.'; end if;
end;
$$;

create or replace function public.admin_delete_head_management_payroll(p_payroll_row_id uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators can delete Head management payroll records.';
 end if;
 delete from public.head_management_payroll_rows where id=p_payroll_row_id;
 if not found then raise exception 'Head management payroll record not found.'; end if;
end;
$$;

create or replace function public.admin_delete_head_management_review(p_review_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare v_review public.head_management_reviews%rowtype; v_latest public.head_management_reviews%rowtype;
 v_score numeric; v_bonus numeric; v_start date;
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators can delete Head management reviews.';
 end if;
 select * into v_review from public.head_management_reviews where id=p_review_id for update;
 if not found then raise exception 'Head management review not found.'; end if;
 delete from public.head_management_reviews where id=p_review_id;
 select * into v_latest from public.head_management_reviews where agent_id=v_review.agent_id
 order by review_date desc,created_at desc limit 1;
 if found then
  v_score:=(v_latest.staff_supervision+v_latest.department_performance+v_latest.problem_resolution+
   v_latest.record_keeping+v_latest.leadership_professionalism)::numeric/5;
  v_bonus:=public.head_management_bonus_from_score(v_score);
 else v_score:=null; v_bonus:=0; end if;
 v_start:=(now() at time zone 'Africa/Lagos')::date-(extract(isodow from (now() at time zone 'Africa/Lagos')::date)::integer-1);
 update public.head_management_payroll_rows set performance_score=v_score,bonus_amount=v_bonus,
  bonus_reason=case when v_score is null then 'Awaiting first management review'
   else 'Management performance bonus ('||to_char(v_score,'FM0.00')||'/5)' end
 where agent_id=v_review.agent_id and week_start=v_start and payment_status='unpaid';
 insert into public.property_audit_log(actor_user_id,action,details)
 values(auth.uid(),'head_management_review_deleted',jsonb_build_object('review_id',v_review.id,'agent_id',v_review.agent_id));
end;
$$;

revoke all on function public.admin_submit_head_management_review(uuid,integer,integer,integer,integer,integer,text,text,text) from public,anon;
revoke all on function public.admin_generate_head_management_payroll() from public,anon;
revoke all on function public.admin_mark_head_management_paid(uuid) from public,anon;
revoke all on function public.admin_delete_head_management_payroll(uuid) from public,anon;
revoke all on function public.admin_delete_head_management_review(uuid) from public,anon;
grant execute on function public.admin_submit_head_management_review(uuid,integer,integer,integer,integer,integer,text,text,text) to authenticated;
grant execute on function public.admin_generate_head_management_payroll() to authenticated;
grant execute on function public.admin_mark_head_management_paid(uuid) to authenticated;
grant execute on function public.admin_delete_head_management_payroll(uuid) to authenticated;
grant execute on function public.admin_delete_head_management_review(uuid) to authenticated;

commit;
