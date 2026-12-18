-- Waiver retraction is reversible only through a new waiver; preserve the original row and audit trail.
alter table public.property_tax_waivers
  add column if not exists retracted_at timestamptz,
  add column if not exists retracted_by uuid references auth.users(id),
  add column if not exists retraction_reason text;

create or replace function public.get_property_audit_actor_names(p_user_ids uuid[])
returns table(user_id uuid, display_name text)
language sql
stable
security definer
set search_path=public
as $$
  select p.user_id,
         coalesce(nullif(trim(a.name),''), case when p.role='admin' then 'Administrator' else 'Staff member' end) as display_name
  from public.profiles p
  left join public.agents a on a.id=p.agent_id
  where p.user_id=any(coalesce(p_user_ids,'{}'::uuid[]))
    and public.current_user_role() in ('admin','agent');
$$;

create or replace function public.admin_retract_property_tax_waiver(p_waiver_id uuid,p_reason text)
returns void
language plpgsql
security definer
set search_path=public
as $$
declare
  v_w public.property_tax_waivers%rowtype;
  v_o public.property_tax_obligations%rowtype;
  v_paid numeric(14,2);
  v_active_waived numeric(14,2);
  v_remaining numeric(14,2);
begin
  if auth.uid() is null or (
    public.current_user_role()<>'admin'
    and public.current_staff_role() not in ('Head of Real Estate','Senior Estate Agent')
  ) then
    raise exception 'Management approval required';
  end if;
  if length(trim(coalesce(p_reason,'')))<5 then
    raise exception 'Enter a retraction reason of at least 5 characters';
  end if;

  select * into v_w from public.property_tax_waivers where id=p_waiver_id for update;
  if not found then raise exception 'Waiver record not found'; end if;
  if v_w.retracted_at is not null then raise exception 'This waiver has already been retracted'; end if;

  select * into v_o from public.property_tax_obligations where id=v_w.obligation_id for update;
  if not found then raise exception 'Tax obligation not found'; end if;
  select coalesce(sum(amount_received),0) into v_paid
    from public.property_tax_payments
    where obligation_id=v_w.obligation_id and status='approved';
  select coalesce(sum(amount_waived),0) into v_active_waived
    from public.property_tax_waivers
    where obligation_id=v_w.obligation_id and retracted_at is null and id<>v_w.id;

  update public.property_tax_waivers
    set retracted_at=now(), retracted_by=auth.uid(), retraction_reason=trim(p_reason)
    where id=p_waiver_id;

  v_remaining:=greatest(0,round(v_o.amount_due-v_paid-v_active_waived,2));
  update public.property_tax_obligations
    set status=case
      when v_remaining<=0 then case when v_paid>=v_o.amount_due then 'paid' else 'waived' end
      when v_o.due_date < current_date then 'overdue'
      else 'due'
    end
    where id=v_w.obligation_id;

  insert into public.property_audit_log(actor_user_id,obligation_id,action,details)
    values(auth.uid(),v_w.obligation_id,'tax_waiver_retracted',
      jsonb_build_object('waiver_id',v_w.id,'amount',v_w.amount_waived,'original_reason',v_w.reason,'retraction_reason',trim(p_reason)));
end;
$$;

revoke all on function public.get_property_audit_actor_names(uuid[]) from public,anon;
grant execute on function public.get_property_audit_actor_names(uuid[]) to authenticated;
revoke all on function public.admin_retract_property_tax_waiver(uuid,text) from public,anon;
grant execute on function public.admin_retract_property_tax_waiver(uuid,text) to authenticated;
