-- PRIME CITY: document deletion controls and approval workflow.
begin;

create table if not exists public.property_document_delete_requests (
 id uuid primary key default gen_random_uuid(),
 document_id uuid not null,
 property_id uuid not null references public.properties(id) on delete cascade,
 document_name text not null,
 document_url text not null,
 requested_by uuid not null references auth.users(id),
 requested_at timestamptz not null default now(),
 status text not null default 'pending' check(status in ('pending','approved','rejected')),
 reviewed_by uuid references auth.users(id),
 reviewed_at timestamptz,
 review_reason text
);

create index if not exists property_document_delete_requests_status_idx
 on public.property_document_delete_requests(status,requested_at desc);
create unique index if not exists one_pending_document_delete_request
 on public.property_document_delete_requests(document_id) where status='pending';

alter table public.property_document_delete_requests enable row level security;
drop policy if exists "staff read document deletion requests" on public.property_document_delete_requests;
create policy "staff read document deletion requests"
 on public.property_document_delete_requests for select to authenticated
 using(public.current_user_role() in ('admin','agent'));
grant select on public.property_document_delete_requests to authenticated;

create or replace function public.submit_property_document_delete_request(p_document_id uuid)
returns uuid language plpgsql security definer set search_path=public as $$
declare v_doc public.property_documents%rowtype; v_id uuid;
begin
 if auth.uid() is null or public.current_user_role()<>'agent' then
  raise exception 'Staff sign-in required';
 end if;
 select * into v_doc from public.property_documents where id=p_document_id;
 if not found then raise exception 'Document not found'; end if;
 insert into public.property_document_delete_requests
  (document_id,property_id,document_name,document_url,requested_by)
 values(v_doc.id,v_doc.property_id,v_doc.document_name,v_doc.document_url,auth.uid())
 returning id into v_id;
 return v_id;
end;
$$;

create or replace function public.admin_review_property_document_delete(
 p_request_id uuid,p_approve boolean,p_reason text default null
) returns void language plpgsql security definer set search_path=public as $$
declare v_req public.property_document_delete_requests%rowtype;
begin
 if auth.uid() is null or public.current_user_role()<>'admin' then
  raise exception 'Admin permission required';
 end if;
 select * into v_req from public.property_document_delete_requests
 where id=p_request_id for update;
 if not found or v_req.status<>'pending' then
  raise exception 'Document deletion request is no longer pending';
 end if;
 if v_req.requested_by=auth.uid() then
  raise exception 'You cannot approve your own deletion request';
 end if;
 if p_approve then
  delete from public.property_documents where id=v_req.document_id;
  update public.property_document_delete_requests
   set status='approved',reviewed_by=auth.uid(),reviewed_at=now(),
       review_reason=nullif(trim(coalesce(p_reason,'')),'')
   where id=p_request_id;
 else
  if length(trim(coalesce(p_reason,'')))<3 then
   raise exception 'Enter a reason of at least 3 characters';
  end if;
  update public.property_document_delete_requests
   set status='rejected',reviewed_by=auth.uid(),reviewed_at=now(),
       review_reason=trim(p_reason)
   where id=p_request_id;
 end if;
end;
$$;

create or replace function public.admin_delete_property_document(p_document_id uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
 if auth.uid() is null or public.current_user_role()<>'admin' then
  raise exception 'Admin permission required';
 end if;
 delete from public.property_documents where id=p_document_id;
 if not found then raise exception 'Document not found'; end if;
end;
$$;

revoke all on function public.submit_property_document_delete_request(uuid) from public,anon;
revoke all on function public.admin_review_property_document_delete(uuid,boolean,text) from public,anon;
revoke all on function public.admin_delete_property_document(uuid) from public,anon;
grant execute on function public.submit_property_document_delete_request(uuid) to authenticated;
grant execute on function public.admin_review_property_document_delete(uuid,boolean,text) to authenticated;
grant execute on function public.admin_delete_property_document(uuid) to authenticated;

commit;
