begin;
create or replace function public.list_staff_chat_directory()
returns table(user_id uuid, display_name text, staff_role text)
language sql stable security definer set search_path=public
as $$
  select p.user_id,
    coalesce(nullif(a.name,''), nullif(p.login_email,''), 'PRIME CITY Staff') as display_name,
    coalesce(p.staff_role,a.rank,case when p.role='admin' then 'Administrator' else 'Staff' end) as staff_role
  from public.profiles p
  left join public.agents a on a.id=p.agent_id
  where p.role in ('admin','agent')
  order by display_name;
$$;
revoke all on function public.list_staff_chat_directory() from public;
grant execute on function public.list_staff_chat_directory() to authenticated;
commit;
