-- PRIME CITY: Estate Agent weekly performance bonus reviews and payroll.
-- Bonus is separate from the existing 5% commission on confirmed personal sales.
begin;

create table if not exists public.agent_bonus_reviews (
 id uuid primary key default gen_random_uuid(),
 agent_id uuid not null references public.agents(id) on delete cascade,
 review_date date not null default (now() at time zone 'Africa/Lagos')::date,
 customer_service integer not null check(customer_service between 1 and 5),
 issue_resolution integer not null check(issue_resolution between 1 and 5),
 record_keeping integer not null check(record_keeping between 1 and 5),
 reliability integer not null check(reliability between 1 and 5),
 professionalism integer not null check(professionalism between 1 and 5),
 strengths text,
 improvements text,
 management_notes text,
 reviewed_by uuid references auth.users(id) on delete set null,
 created_at timestamptz not null default now()
);
create index if not exists agent_bonus_reviews_agent_date_idx
 on public.agent_bonus_reviews(agent_id,review_date desc,created_at desc);

create table if not exists public.agent_bonus_payroll_rows (
 id uuid primary key default gen_random_uuid(),
 week_start date not null,
 week_end date not null,
 agent_id uuid not null references public.agents(id) on delete restrict,
 performance_score numeric(3,2),
 bonus_amount numeric(14,2) not null default 0 check(bonus_amount between 0 and 250000),
 bonus_reason text,
 payment_status text not null default 'unpaid' check(payment_status in ('unpaid','paid')),
 paid_at timestamptz,
 paid_by uuid references auth.users(id) on delete set null,
 created_at timestamptz not null default now(),
 unique(week_start,agent_id),
 check(week_end=week_start+6)
);
create index if not exists agent_bonus_payroll_week_idx
 on public.agent_bonus_payroll_rows(week_start desc,payment_status);

alter table public.agent_bonus_reviews enable row level security;
alter table public.agent_bonus_payroll_rows enable row level security;
drop policy if exists "admins manage Agent bonus reviews" on public.agent_bonus_reviews;
create policy "admins manage Agent bonus reviews" on public.agent_bonus_reviews for all to authenticated
 using(public.current_user_role()='admin') with check(public.current_user_role()='admin');
drop policy if exists "admins and agents read Agent bonus payroll" on public.agent_bonus_payroll_rows;
create policy "admins and agents read Agent bonus payroll" on public.agent_bonus_payroll_rows for select to authenticated
 using(public.current_user_role()='admin' or agent_id=public.current_agent_id());
grant select on public.agent_bonus_reviews,public.agent_bonus_payroll_rows to authenticated;
revoke insert,update,delete on public.agent_bonus_reviews from anon,authenticated;
revoke insert,update,delete on public.agent_bonus_payroll_rows from anon,authenticated;

create or replace function public.agent_bonus_from_score(p_score numeric)
returns numeric language sql immutable as $$
 select case when p_score is null or p_score<3 then 0
  when p_score<3.5 then 50000
  when p_score<4 then 100000
  when p_score<4.5 then 150000
  when p_score<5 then 200000
  else 250000 end::numeric;
$$;

create or replace function public.admin_submit_agent_bonus_review(
 p_agent_id uuid,p_customer_service integer,p_issue_resolution integer,p_record_keeping integer,
 p_reliability integer,p_professionalism integer,p_strengths text default null,
 p_improvements text default null,p_management_notes text default null
) returns uuid language plpgsql security definer set search_path=public as $$
declare v_id uuid;
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators can submit Agent performance bonus reviews.';
 end if;
 if extract(isodow from (now() at time zone 'Africa/Lagos'))<>6 then
  raise exception 'Agent performance bonus reviews are submitted on Saturday WAT.';
 end if;
 if not exists(select 1 from public.agents where id=p_agent_id
  and rank in ('Junior Estate Agent','Estate Agent','Senior Estate Agent')
  and active=true and deleted_at is null) then
  raise exception 'Select an active Estate Agent.';
 end if;
 insert into public.agent_bonus_reviews(agent_id,review_date,customer_service,issue_resolution,
  record_keeping,reliability,professionalism,strengths,improvements,management_notes,reviewed_by)
 values(p_agent_id,(now() at time zone 'Africa/Lagos')::date,p_customer_service,p_issue_resolution,
  p_record_keeping,p_reliability,p_professionalism,nullif(trim(coalesce(p_strengths,'')),''),
  nullif(trim(coalesce(p_improvements,'')),''),nullif(trim(coalesce(p_management_notes,'')),''),auth.uid())
 returning id into v_id;
 return v_id;
end;
$$;

create or replace function public.admin_generate_agent_bonus_payroll()
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_today date := (now() at time zone 'Africa/Lagos')::date;
 v_start date; v_end date; v_count integer;
begin
 if auth.role() is distinct from 'service_role' and public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators or payroll service can generate Agent bonuses.';
 end if;
 v_start:=v_today-(extract(isodow from v_today)::integer-1);v_end:=v_start+6;
 insert into public.agent_bonus_payroll_rows(week_start,week_end,agent_id,performance_score,bonus_amount,bonus_reason)
 select v_start,v_end,a.id,
  case when r.id is null then null else
   (r.customer_service+r.issue_resolution+r.record_keeping+r.reliability+r.professionalism)::numeric/5 end,
  public.agent_bonus_from_score(case when r.id is null then null else
   (r.customer_service+r.issue_resolution+r.record_keeping+r.reliability+r.professionalism)::numeric/5 end),
  case when r.id is null then 'Awaiting first performance review' else
   'Agent performance bonus ('||to_char((r.customer_service+r.issue_resolution+r.record_keeping+r.reliability+r.professionalism)::numeric/5,'FM0.00')||'/5)' end
 from public.agents a
 left join lateral(select ar.* from public.agent_bonus_reviews ar where ar.agent_id=a.id
  order by ar.review_date desc,ar.created_at desc limit 1) r on true
 where a.rank in ('Junior Estate Agent','Estate Agent','Senior Estate Agent')
  and a.active=true and a.deleted_at is null
 on conflict(week_start,agent_id) do update set performance_score=excluded.performance_score,
  bonus_amount=excluded.bonus_amount,bonus_reason=excluded.bonus_reason
 where public.agent_bonus_payroll_rows.payment_status='unpaid';
 get diagnostics v_count=row_count;
 return jsonb_build_object('success',true,'week_start',v_start,'week_end',v_end,'rows_created',v_count);
end;
$$;

create or replace function public.admin_mark_agent_bonus_paid(p_payroll_row_id uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators can mark Agent bonuses as paid.';
 end if;
 update public.agent_bonus_payroll_rows set payment_status='paid',paid_at=now(),paid_by=auth.uid()
 where id=p_payroll_row_id and payment_status='unpaid';
 if not found then raise exception 'Unpaid Agent bonus record not found.'; end if;
end;
$$;

create or replace function public.admin_delete_agent_bonus_payroll(p_payroll_row_id uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators can delete Agent bonus payroll records.';
 end if;
 delete from public.agent_bonus_payroll_rows where id=p_payroll_row_id;
 if not found then raise exception 'Agent bonus payroll record not found.'; end if;
end;
$$;

create or replace function public.admin_delete_agent_bonus_review(p_review_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare v_review public.agent_bonus_reviews%rowtype;v_latest public.agent_bonus_reviews%rowtype;
 v_score numeric;v_bonus numeric;v_start date;
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
  raise exception 'Only administrators can delete Agent bonus reviews.';
 end if;
 select * into v_review from public.agent_bonus_reviews where id=p_review_id for update;
 if not found then raise exception 'Agent bonus review not found.';end if;
 delete from public.agent_bonus_reviews where id=p_review_id;
 select * into v_latest from public.agent_bonus_reviews where agent_id=v_review.agent_id
  order by review_date desc,created_at desc limit 1;
 if found then
  v_score:=(v_latest.customer_service+v_latest.issue_resolution+v_latest.record_keeping+
   v_latest.reliability+v_latest.professionalism)::numeric/5;
  v_bonus:=public.agent_bonus_from_score(v_score);
 else v_score:=null;v_bonus:=0;end if;
 v_start:=(now() at time zone 'Africa/Lagos')::date-
  (extract(isodow from (now() at time zone 'Africa/Lagos')::date)::integer-1);
 update public.agent_bonus_payroll_rows set performance_score=v_score,bonus_amount=v_bonus,
  bonus_reason=case when v_score is null then 'Awaiting first performance review'
   else 'Agent performance bonus ('||to_char(v_score,'FM0.00')||'/5)' end
 where agent_id=v_review.agent_id and week_start=v_start and payment_status='unpaid';
 insert into public.property_audit_log(actor_user_id,action,details)
 values(auth.uid(),'agent_bonus_review_deleted',jsonb_build_object('review_id',v_review.id,'agent_id',v_review.agent_id));
end;
$$;

revoke all on function public.admin_submit_agent_bonus_review(uuid,integer,integer,integer,integer,integer,text,text,text) from public,anon;
revoke all on function public.admin_generate_agent_bonus_payroll() from public,anon;
revoke all on function public.admin_mark_agent_bonus_paid(uuid) from public,anon;
revoke all on function public.admin_delete_agent_bonus_payroll(uuid) from public,anon;
revoke all on function public.admin_delete_agent_bonus_review(uuid) from public,anon;
grant execute on function public.admin_submit_agent_bonus_review(uuid,integer,integer,integer,integer,integer,text,text,text) to authenticated;
grant execute on function public.admin_generate_agent_bonus_payroll() to authenticated;
grant execute on function public.admin_mark_agent_bonus_paid(uuid) to authenticated;
grant execute on function public.admin_delete_agent_bonus_payroll(uuid) to authenticated;
grant execute on function public.admin_delete_agent_bonus_review(uuid) to authenticated;
commit;
