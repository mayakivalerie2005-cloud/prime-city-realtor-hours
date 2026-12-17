-- PRIME CITY payroll and agent lifecycle Discord notifications.
-- Delivery is handled by the agent-discord-notifications Edge Function.
begin;

create table if not exists public.agent_discord_notifications (
  id uuid primary key default gen_random_uuid(),
  event_key text not null,
  recipient_type text not null check (recipient_type in ('management','agent')),
  recipient_discord_id text not null,
  agent_id uuid references public.agents(id) on delete set null,
  message_content text not null,
  status text not null default 'pending' check (status in ('pending','sent','failed')),
  attempts integer not null default 0,
  last_error text,
  sent_at timestamptz,
  created_at timestamptz not null default now(),
  unique(event_key, recipient_type, recipient_discord_id)
);
create index if not exists agent_discord_notifications_pending_idx
  on public.agent_discord_notifications(status, created_at);

alter table public.agent_discord_notifications enable row level security;
drop policy if exists "admins read agent discord notifications" on public.agent_discord_notifications;
create policy "admins read agent discord notifications"
  on public.agent_discord_notifications for select to authenticated
  using (public.current_user_role() = 'admin');
grant select on public.agent_discord_notifications to authenticated;
grant all privileges on public.agent_discord_notifications to service_role;

create or replace function public.queue_prime_city_management_notification(
  p_event_key text, p_message text
) returns void language plpgsql security definer set search_path=public as $$
declare v_channel text := current_setting('app.settings.prime_city_notification_channel_id', true);
begin
  -- Channel ID is passed by the Edge Function from its secret; this helper is
  -- intentionally not used for management messages without a configured target.
  if v_channel is not null and length(trim(v_channel)) > 0 then
    insert into public.agent_discord_notifications(event_key,recipient_type,recipient_discord_id,message_content)
    values(p_event_key,'management',v_channel,p_message)
    on conflict do nothing;
  end if;
end $$;

create or replace function public.queue_prime_city_agent_notification(
  p_event_key text, p_agent_id uuid, p_message text
) returns void language plpgsql security definer set search_path=public as $$
declare v_discord text;
begin
  select discord_user_id into v_discord from public.agents where id=p_agent_id;
  if v_discord is not null and trim(v_discord) <> '' then
    insert into public.agent_discord_notifications(event_key,recipient_type,recipient_discord_id,agent_id,message_content)
    values(p_event_key,'agent',v_discord,p_agent_id,p_message)
    on conflict do nothing;
  end if;
end $$;

-- Event trigger: sale submitted, approved, or rejected.
create or replace function public.notify_prime_city_sale_change()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_agent_name text;
begin
  select name into v_agent_name from public.agents where id=new.agent_id;
  if tg_op='INSERT' then
    perform public.queue_prime_city_management_notification(
      'sale-submitted:'||new.id,
      '📝 **New sale submitted**'||E'\nAgent: '||coalesce(v_agent_name,'Unknown')||
      E'\nProperty: '||new.property_ref||E'\nAmount: $'||to_char(new.amount,'FM999,999,999,990.00')||
      E'\nStatus: Pending approval'
    );
  elsif old.status is distinct from new.status then
    if new.status='sold' then
      perform public.queue_prime_city_agent_notification(
        'sale-approved:'||new.id,new.agent_id,
        '✅ **Your sale has been approved!**'||E'\nProperty: '||new.property_ref||
        E'\nSale amount: $'||to_char(new.amount,'FM999,999,999,990.00')||
        E'\nThe sale now counts towards your commission and promotion assessment.'
      );
    elsif new.status='pending' then
      perform public.queue_prime_city_agent_notification(
        'sale-rejected:'||new.id,new.agent_id,
        '❌ **Your sale was returned to pending status.**'||E'\nProperty: '||new.property_ref||
        E'\nSale amount: $'||to_char(new.amount,'FM999,999,999,990.00')||
        E'\nPlease contact management if you need clarification.'
      );
    end if;
  end if;
  return new;
end $$;
drop trigger if exists prime_city_sale_discord_notification on public.sales;
create trigger prime_city_sale_discord_notification
after insert or update of status on public.sales
for each row execute function public.notify_prime_city_sale_change();

-- New agent and agent archive/restore lifecycle.
create or replace function public.notify_prime_city_agent_lifecycle()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if tg_op='INSERT' then
    perform public.queue_prime_city_management_notification(
      'agent-created:'||new.id,
      '👤 **New agent created**'||E'\nAgent: '||new.name||E'\nRank: '||coalesce(new.rank,'Not set')
    );
  elsif coalesce(old.deleted_at is not null,false) is distinct from coalesce(new.deleted_at is not null,false) then
    perform public.queue_prime_city_management_notification(
      case when new.deleted_at is null then 'agent-restored:' else 'agent-archived:' end||new.id,
      case when new.deleted_at is null then '♻️ **Agent restored**' else '📦 **Agent archived**' end||
      E'\nAgent: '||new.name
    );
  end if;
  return new;
end $$;
drop trigger if exists prime_city_agent_lifecycle_discord_notification on public.agents;
create trigger prime_city_agent_lifecycle_discord_notification
after insert or update of deleted_at on public.agents
for each row execute function public.notify_prime_city_agent_lifecycle();

-- Rank change notifications to the agent and management.
create or replace function public.notify_prime_city_rank_change()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if old.rank is distinct from new.rank then
    perform public.queue_prime_city_agent_notification(
      'rank-change:'||new.id||':'||coalesce(new.rank,'none'),new.id,
      '🎉 **Your PRIME CITY rank has changed!**'||E'\nPrevious rank: '||coalesce(old.rank,'Not set')||
      E'\nNew rank: **'||coalesce(new.rank,'Not set')||'**'
    );
    perform public.queue_prime_city_management_notification(
      'rank-change:'||new.id||':'||coalesce(new.rank,'none'),
      '🏅 **Agent rank changed**'||E'\nAgent: '||new.name||
      E'\nPrevious rank: '||coalesce(old.rank,'Not set')||
      E'\nNew rank: **'||coalesce(new.rank,'Not set')||'**'
    );
  end if;
  return new;
end $$;
drop trigger if exists prime_city_agent_rank_discord_notification on public.agents;
create trigger prime_city_agent_rank_discord_notification
after update of rank on public.agents
for each row execute function public.notify_prime_city_rank_change();

-- Promotion outcome notifications.
create or replace function public.notify_prime_city_promotion_outcome()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_name text; v_rank text;
begin
  select name,rank into v_name,v_rank from public.agents where id=new.agent_id;
  if new.eligible and (tg_op='INSERT' or (old.eligible is distinct from new.eligible)) then
    perform public.queue_prime_city_agent_notification(
      'promotion-eligible:'||new.id,new.agent_id,
      '🌟 **You are eligible for a promotion review!**'||E'\nYour confirmed sales met the promotion targets.'||
      E'\nWeekly sales: '||new.sold_count_7d||'/'||new.weekly_target||
      E'\n30-day sales: '||new.sold_count_30d||'/'||new.thirty_day_target||
      E'\nManagement will make the final decision.'
    );
  end if;
  if tg_op='UPDATE' and old.outcome is distinct from new.outcome and new.outcome in ('approved','declined') then
    perform public.queue_prime_city_agent_notification(
      'promotion-outcome:'||new.id||':'||new.outcome,new.agent_id,
      case when new.outcome='approved' then '🎉 **Your promotion has been approved!**' else '📋 **Your promotion request was declined.**' end||
      E'\n'||case when new.outcome='approved' then 'Your new rank is '||coalesce(v_rank,'updated')||'.' else 'Keep building your sales record. You can be assessed again at the next weekly review.' end
    );
    if new.outcome='approved' then
      perform public.queue_prime_city_management_notification(
        'promotion-approved:'||new.id,
        '🎉 **Promotion approved**'||E'\nAgent: '||coalesce(v_name,'Unknown')||E'\nNew rank: '||coalesce(v_rank,'Updated')
      );
    end if;
  end if;
  return new;
end $$;
drop trigger if exists prime_city_promotion_discord_notification on public.agent_promotion_assessments;
create trigger prime_city_promotion_discord_notification
after insert or update of eligible,outcome on public.agent_promotion_assessments
for each row execute function public.notify_prime_city_promotion_outcome();

-- Management gets a record of payroll generation. Commission-paid messages must
-- be queued only by the explicit payment-confirmation action, not by payroll creation.
create or replace function public.queue_prime_city_payroll_generated(
  p_week_start date, p_week_end date, p_properties integer, p_sales numeric, p_commission numeric
) returns void language plpgsql security definer set search_path=public as $$
begin
  perform public.queue_prime_city_management_notification(
    'payroll-generated:'||p_week_start::text,
    '📊 **Weekly payroll generated**'||E'\nWeek: '||p_week_start||' to '||p_week_end||' (WAT)'||
    E'\nProperties sold: '||p_properties||
    E'\nTotal sales: $'||to_char(p_sales,'FM999,999,999,990.00')||
    E'\nTotal agent commission: $'||to_char(p_commission,'FM999,999,999,990.00')
  );
end $$;

commit;
