-- PRIME CITY: Property Manager as standalone rank OR additional role.
-- Additive and safe: does not replace the existing property-sale RPC.
begin;

alter table public.agents add column if not exists additional_roles text[] not null default '{}';

alter table public.agents drop constraint if exists agents_rank_check;
alter table public.agents add constraint agents_rank_check
  check (rank is null or rank in ('Junior Estate Agent','Estate Agent','Senior Estate Agent','Head of Real Estate','Property Manager'));

create or replace function public.admin_set_property_manager_role(p_agent_id uuid,p_enabled boolean)
returns void language plpgsql security definer set search_path=public as $pm_role$
declare v_agent public.agents%rowtype;
begin
 if auth.uid() is null or public.current_user_role() is distinct from 'admin' then
   raise exception 'Only an administrator can assign additional staff roles.';
 end if;
 select * into v_agent from public.agents where id=p_agent_id and deleted_at is null for update;
 if not found then raise exception 'Active staff record not found.'; end if;
 if p_enabled then
  update public.agents
    set additional_roles=array(select distinct role_name from unnest(coalesce(additional_roles,'{}'::text[]) || array['Property Manager']) as roles(role_name))
    where id=p_agent_id;
 else
  update public.agents
    set additional_roles=array(select role_name from unnest(coalesce(additional_roles,'{}'::text[])) as roles(role_name) where role_name <> 'Property Manager')
    where id=p_agent_id;
 end if;
 insert into public.property_audit_log(actor_user_id,action,details)
 values(auth.uid(),'property_manager_role_updated',jsonb_build_object('agent_id',p_agent_id,'enabled',p_enabled,'previous_rank',v_agent.rank));
end;
$pm_role$;

revoke all on function public.admin_set_property_manager_role(uuid,boolean) from public,anon;
grant execute on function public.admin_set_property_manager_role(uuid,boolean) to authenticated;

create or replace function public.current_user_has_property_manager_role() returns boolean
language sql stable security definer set search_path=public as $pm_check$
 select coalesce((
   select p.staff_role='Property Manager'
     or a.rank='Property Manager'
     or coalesce(a.additional_roles,'{}'::text[]) @> array['Property Manager']::text[]
   from public.profiles p left join public.agents a on a.id=p.agent_id
   where p.user_id=auth.uid()
 ),false);
$pm_check$;
revoke all on function public.current_user_has_property_manager_role() from public,anon;
grant execute on function public.current_user_has_property_manager_role() to authenticated;

-- Restore the established sale-submission RPC. The existing BEFORE trigger
-- blocks only standalone Property Managers (rank = Property Manager).
-- Agents with Property Manager as an additional role retain sales access.
create or replace function public.submit_property_sale(
  p_property_ref text,
  p_amount numeric,
  p_sold_at date,
  p_agent_id uuid default null
)
returns uuid language plpgsql security definer set search_path=public
as $submit_sale$
declare
  v_role text;
  v_agent_id uuid;
  v_sale_id uuid;
begin
  if auth.uid() is null then raise exception 'Please sign in to submit a sale.'; end if;
  select role,agent_id into v_role,v_agent_id from public.profiles where user_id=auth.uid();
  if v_role not in ('admin','agent') then raise exception 'Staff access required.'; end if;
  if v_role='agent' then v_agent_id:=v_agent_id; else v_agent_id:=p_agent_id; end if;
  if v_agent_id is null then raise exception 'Select the agent responsible for this sale.'; end if;
  if not exists(select 1 from public.agents where id=v_agent_id and active=true and deleted_at is null) then
    raise exception 'The selected agent is not active.';
  end if;
  if length(trim(coalesce(p_property_ref,''))) not between 1 and 120 then
    raise exception 'Enter a property reference (1–120 characters).';
  end if;
  if p_amount is null or p_amount<=0 then raise exception 'Sale amount must be greater than zero.'; end if;
  if p_sold_at is null then raise exception 'Choose the sale date.'; end if;
  insert into public.sales(agent_id,property_ref,amount,sold_at,status)
  values(v_agent_id,trim(p_property_ref),p_amount,p_sold_at,'pending')
  returning id into v_sale_id;
  return v_sale_id;
end;
$submit_sale$;
revoke all on function public.submit_property_sale(text,numeric,date,uuid) from public,anon;
grant execute on function public.submit_property_sale(text,numeric,date,uuid) to authenticated;

create or replace function public.admin_set_property_manager_salary(p_agent_id uuid,p_weekly_salary numeric)
returns void language plpgsql security definer set search_path=public as $pm_salary$
begin
 if public.current_user_role() is distinct from 'admin' then
   raise exception 'Only administrators can set Property Manager salaries.';
 end if;
 if p_weekly_salary is null or p_weekly_salary<0 then
   raise exception 'Weekly salary must be zero or greater.';
 end if;
 if not exists(select 1 from public.agents where id=p_agent_id and deleted_at is null
   and (rank='Property Manager' or coalesce(additional_roles,'{}'::text[]) @> array['Property Manager']::text[])) then
   raise exception 'Select an active Property Manager.';
 end if;
 insert into public.property_manager_pay_settings(agent_id,weekly_salary,active,updated_by)
 values(p_agent_id,p_weekly_salary,true,auth.uid())
 on conflict(agent_id) do update set weekly_salary=excluded.weekly_salary,active=true,updated_at=now(),updated_by=auth.uid();
end;
$pm_salary$;

create or replace function public.admin_generate_property_manager_payroll() returns jsonb
language plpgsql security definer set search_path=public as $pm_payroll$
declare
 v_today date := (now() at time zone 'Africa/Lagos')::date;
 v_start date; v_end date; v_count integer;
begin
 if auth.role() is distinct from 'service_role' and public.current_user_role() is distinct from 'admin' then
   raise exception 'Only administrators or the payroll service can generate Property Manager payroll.';
 end if;
 v_start:=v_today-(extract(isodow from v_today)::integer-1);
 v_end:=v_start+6;
 insert into public.property_manager_payroll_rows(week_start,week_end,agent_id,base_salary)
 select v_start,v_end,a.id,s.weekly_salary
 from public.agents a
 join public.property_manager_pay_settings s on s.agent_id=a.id and s.active=true
 where (a.rank='Property Manager' or coalesce(a.additional_roles,'{}'::text[]) @> array['Property Manager']::text[])
   and a.active=true and a.deleted_at is null
 on conflict(week_start,agent_id) do update
   set base_salary=excluded.base_salary
   where public.property_manager_payroll_rows.payment_status='unpaid';
 get diagnostics v_count=row_count;
 return jsonb_build_object('success',true,'week_start',v_start,'week_end',v_end,'rows_created',v_count);
end;
$pm_payroll$;

drop policy if exists "property managers and management read support requests" on public.property_manager_requests;
create policy "property managers and management read support requests"
on public.property_manager_requests for select to authenticated
using(public.current_user_role()='admin' or public.current_staff_role()='Head of Real Estate'
  or public.current_user_has_property_manager_role() or submitted_by=auth.uid());

drop policy if exists "property managers submit support requests" on public.property_manager_requests;
create policy "property managers submit support requests"
on public.property_manager_requests for insert to authenticated
with check(public.current_user_role()='agent' and public.current_user_has_property_manager_role()
  and submitted_by=auth.uid());

drop policy if exists "property managers update assigned support requests" on public.property_manager_requests;
create policy "property managers update assigned support requests"
on public.property_manager_requests for update to authenticated
using(public.current_user_has_property_manager_role()
  and (assigned_to=public.current_agent_id() or submitted_by=auth.uid()))
with check(public.current_user_has_property_manager_role()
  and (assigned_to=public.current_agent_id() or submitted_by=auth.uid()));

drop policy if exists "management manage support requests" on public.property_manager_requests;
create policy "management manage support requests"
on public.property_manager_requests for all to authenticated
using(public.current_user_role()='admin' or public.current_staff_role()='Head of Real Estate')
with check(public.current_user_role()='admin' or public.current_staff_role()='Head of Real Estate');

commit;