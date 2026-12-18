-- PRIME CITY: link the existing administrator login to a Head of Real Estate agent record.
-- This does not create or modify an Auth login. It links the currently signed-in admin only.
begin;
create or replace function public.admin_link_own_account_as_head_agent(
  p_email text,
  p_full_name text,
  p_contact text
) returns uuid
language plpgsql security definer set search_path=public
as $$
declare
  v_user_id uuid := auth.uid();
  v_agent_id uuid;
  v_auth_email text;
begin
  if v_user_id is null or public.current_user_role() is distinct from 'admin' then
    raise exception 'Sign in using your existing administrator account.';
  end if;
  select lower(email) into v_auth_email from auth.users where id=v_user_id;
  if v_auth_email is null or v_auth_email <> lower(trim(coalesce(p_email,''))) then
    raise exception 'The email must match the currently signed-in administrator account.';
  end if;
  if length(trim(coalesce(p_full_name,''))) not between 1 and 100 then
    raise exception 'Enter your name (1–100 characters).';
  end if;
  if length(trim(coalesce(p_contact,''))) not between 1 and 120 then
    raise exception 'Contact information is required (1–120 characters).';
  end if;
  if exists(select 1 from public.profiles where user_id=v_user_id and agent_id is not null) then
    raise exception 'Your administrator account is already linked to an agent record.';
  end if;
  insert into public.agents(name,contact,rank,active)
    values(trim(p_full_name),trim(p_contact),'Head of Real Estate',true)
    returning id into v_agent_id;
  update public.profiles
    set agent_id=v_agent_id, staff_role='Head of Real Estate', login_email=v_auth_email
    where user_id=v_user_id and role='admin';
  if not found then
    delete from public.agents where id=v_agent_id;
    raise exception 'Administrator profile not found or not eligible for linking.';
  end if;
  return v_agent_id;
end;
$$;
revoke all on function public.admin_link_own_account_as_head_agent(text,text,text) from public;
grant execute on function public.admin_link_own_account_as_head_agent(text,text,text) to authenticated;
commit;
