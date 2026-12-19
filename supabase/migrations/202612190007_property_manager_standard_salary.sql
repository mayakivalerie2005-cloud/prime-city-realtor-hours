-- PRIME CITY: standardise weekly Property Manager salary at $800,000.
-- Applies to all current active Property Managers and gives future appointments
-- the same starting salary unless an administrator later changes it.
begin;

insert into public.property_manager_pay_settings(agent_id,weekly_salary,active,updated_by)
select a.id,800000,true,auth.uid()
from public.agents a
where a.deleted_at is null
  and a.active=true
  and (
    a.rank='Property Manager'
    or coalesce(a.additional_roles,'{}'::text[]) @> array['Property Manager']::text[]
  )
on conflict(agent_id) do update
set weekly_salary=800000,
    active=true,
    updated_at=now(),
    updated_by=auth.uid();

-- Refresh already-generated unpaid salary rows; never alter a paid record.
update public.property_manager_payroll_rows r
set base_salary=800000
from public.agents a
where r.agent_id=a.id
  and r.payment_status='unpaid'
  and a.deleted_at is null
  and a.active=true
  and (
    a.rank='Property Manager'
    or coalesce(a.additional_roles,'{}'::text[]) @> array['Property Manager']::text[]
  );

create or replace function public.set_default_property_manager_salary()
returns trigger
language plpgsql
security definer
set search_path=public
as $$
begin
  if new.deleted_at is null
     and new.active=true
     and (
       new.rank='Property Manager'
       or coalesce(new.additional_roles,'{}'::text[]) @> array['Property Manager']::text[]
     ) then
    insert into public.property_manager_pay_settings(agent_id,weekly_salary,active,updated_by)
    values(new.id,800000,true,null)
    on conflict(agent_id) do nothing;
  end if;
  return new;
end;
$$;

drop trigger if exists property_manager_default_salary on public.agents;
create trigger property_manager_default_salary
after insert or update of rank,additional_roles,active,deleted_at
on public.agents
for each row
execute function public.set_default_property_manager_salary();

commit;
