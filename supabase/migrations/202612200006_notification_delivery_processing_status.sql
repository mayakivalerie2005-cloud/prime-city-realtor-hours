-- PRIME CITY: include in-progress Discord delivery state in the notification outbox.
begin;

alter table public.property_discord_notifications
  drop constraint if exists property_discord_notifications_status_check;

alter table public.property_discord_notifications
  add constraint property_discord_notifications_status_check
  check (status in ('pending','processing','sent','failed'));

commit;
