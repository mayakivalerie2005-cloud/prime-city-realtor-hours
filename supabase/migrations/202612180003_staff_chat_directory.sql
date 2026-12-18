begin;
create or replace function public.list_staff_chat_directory()
returns table(user_id uuid, display_name text, staff_role text)
language plpgsql stable security definer set search_path=public
as $$
begin
  if auth.uid() is null or coalesce(public.current_user_role(),'') not in ('admin','agent') then
    raise exception 'Approved staff access required.';
  end if;
  return query
    select p.user_id,
      coalesce(nullif(a.name,''), case when p.role='admin' then 'Administrator' else 'PRIME CITY Staff' end) as display_name,
      coalesce(p.staff_role,a.rank,case when p.role='admin' then 'Administrator' else 'Staff' end) as staff_role
    from public.profiles p
    left join public.agents a on a.id=p.agent_id
    where p.role in ('admin','agent')
    order by 2;
end;
$$;
revoke all on function public.list_staff_chat_directory() from public;
grant execute on function public.list_staff_chat_directory() to authenticated;
commit;
