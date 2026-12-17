-- PRIME CITY: extend management promotion reviews to non-agent staff.
-- Staff reviews are manually entered by administrators; agent reviews continue
-- to use the linked agents table and existing performance metrics.

begin;

alter table public.agent_performance_reviews
  alter column agent_id drop not null;

alter table public.agent_performance_reviews
  add column if not exists subject_type text not null default 'agent'
    check (subject_type in ('agent','staff')),
  add column if not exists staff_name text,
  add column if not exists current_position text,
  add column if not exists proposed_position text;

-- Require a linked agent for agent reviews and a staff name for staff reviews.
alter table public.agent_performance_reviews
  drop constraint if exists agent_performance_reviews_subject_check;

alter table public.agent_performance_reviews
  add constraint agent_performance_reviews_subject_check
  check (
    (subject_type = 'agent' and agent_id is not null)
    or
    (subject_type = 'staff' and agent_id is null and staff_name is not null)
  );

grant select, insert, update, delete
on public.agent_performance_reviews to authenticated;

commit;
