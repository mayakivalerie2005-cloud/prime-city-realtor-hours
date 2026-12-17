-- Tickety event inbox. Stores verified raw ticket events for safe mapping.
-- Apply only after reviewing against the live Supabase schema.
create table if not exists public.tickety_event_inbox (
  id uuid primary key default gen_random_uuid(),
  event_hash text not null unique,
  event_type text not null,
  ticket_id text,
  payload jsonb not null,
  received_at timestamptz not null default now(),
  processing_status text not null default 'received'
    check (processing_status in ('received','processed','ignored','failed')),
  processing_error text,
  processed_at timestamptz
);

create index if not exists tickety_event_inbox_ticket_idx
  on public.tickety_event_inbox(ticket_id, received_at desc);
create index if not exists tickety_event_inbox_status_idx
  on public.tickety_event_inbox(processing_status, received_at);

alter table public.tickety_event_inbox enable row level security;
-- No client policies: only the Edge Function service role can insert/read events.
