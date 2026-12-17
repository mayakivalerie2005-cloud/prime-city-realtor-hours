-- PRIME CITY: track purchase-agreement delivery and signed return.
begin;
create table if not exists public.property_agreement_deliveries (
 id uuid primary key default gen_random_uuid(),
 property_id uuid not null references public.properties(id) on delete cascade,
 ticket_channel_id text not null,
 document_name text not null,
 draft_attachment_url text not null,
 signed_attachment_url text,
 status text not null default 'awaiting_signature'
   check(status in ('awaiting_signature','signed_completed')),
 sent_by uuid not null references auth.users(id),
 sent_at timestamptz not null default now(),
 completed_by uuid references auth.users(id),
 completed_at timestamptz
);
create index if not exists property_agreement_deliveries_property_idx
 on public.property_agreement_deliveries(property_id,sent_at desc);
alter table public.property_agreement_deliveries enable row level security;
drop policy if exists "staff read agreement deliveries" on public.property_agreement_deliveries;
create policy "staff read agreement deliveries"
 on public.property_agreement_deliveries for select to authenticated
 using(public.current_user_role() in ('admin','agent'));
grant select on public.property_agreement_deliveries to authenticated;
commit;