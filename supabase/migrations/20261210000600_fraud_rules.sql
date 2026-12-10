-- Fraud rules the business can tune. New withdrawals use the saved settings.

create table public.fraud_settings (
  id                  int primary key default 1 check (id = 1),  -- single row
  new_device_on       boolean not null default true,
  new_device_hours    int     not null default 24 check (new_device_hours between 1 and 720),
  velocity_on         boolean not null default true,
  velocity_minutes    int     not null default 30 check (velocity_minutes between 1 and 1440),
  unusual_on          boolean not null default true,
  unusual_multiple    numeric not null default 3 check (unusual_multiple between 1.1 and 100),
  unusual_min_history int     not null default 3 check (unusual_min_history between 1 and 50),
  near_limit_on       boolean not null default true,
  near_limit_percent  int     not null default 80 check (near_limit_percent between 1 and 100),
  odd_hour_on         boolean not null default true,
  odd_start           int     not null default 0 check (odd_start between 0 and 23),
  odd_end             int     not null default 5 check (odd_end between 0 and 24),
  hold_at             int     not null default 2 check (hold_at between 1 and 6),  -- 6 = never hold
  updated_at          timestamptz not null default now()
);
insert into public.fraud_settings default values;

alter table public.fraud_settings enable row level security;
create policy fraud_settings_read on public.fraud_settings for select to anon, authenticated using (true);
grant select on public.fraud_settings to anon, authenticated;

-- is this hour inside [start, end)? start > end wraps past midnight
create function public.in_hours(h int, start_hour int, end_hour int) returns boolean
language sql immutable as $$
  select case when start_hour <= end_hour then h >= start_hour and h < end_hour
              else h >= start_hour or h < end_hour end
$$;

create or replace function public.fraud_signals(w public.withdrawal_attempts, bank_tz text)
returns text[]
language sql stable set search_path = public as $$
  with p as (select * from public.policy),
  s as (select * from public.fraud_settings),
  earlier as (
    select e.amount, e.requested_at, e.device_id, e.status
    from public.withdrawal_attempts e
    where e.client_id = w.client_id
      and e.id is distinct from w.id
      and e.requested_at <= w.requested_at
      and e.status <> 'declined_other'
  ),
  usual as (
    select avg(amount) as avg_amount, count(*) as n
    from earlier
    where requested_at >= w.requested_at - interval '30 days'
      and status in ('approved', 'approved_over_limit')
  )
  select array_remove(array[
    case when s.new_device_on and w.device_id is not null
          and exists (select 1 from earlier where device_id is not null
                      and requested_at < w.requested_at - make_interval(hours => s.new_device_hours))
          and not exists (select 1 from earlier where device_id = w.device_id
                          and requested_at < w.requested_at - make_interval(hours => s.new_device_hours))
         then 'new_device' end,
    case when s.velocity_on and exists (select 1 from earlier
                      where requested_at >= w.requested_at - make_interval(mins => s.velocity_minutes))
         then 'velocity' end,
    case when s.unusual_on and usual.n >= s.unusual_min_history
          and w.amount > s.unusual_multiple * usual.avg_amount then 'unusual_amount' end,
    case when s.near_limit_on and w.amount >= s.near_limit_percent / 100.0 *
              case when (w.requested_at at time zone 'UTC')::date < p.effective_date
                   then p.old_limit else p.new_limit end
         then 'near_limit' end,
    case when s.odd_hour_on and public.in_hours(
              extract(hour from w.requested_at at time zone bank_tz)::int, s.odd_start, s.odd_end)
         then 'odd_hour' end
  ], null)
  from p, s, usual
$$;

create or replace function public.risk_of(signals text[]) returns text
language sql stable set search_path = public as $$
  select case when cardinality(signals) = 0 then 'low'
              when cardinality(signals) >= (select hold_at from public.fraud_settings) then 'high'
              else 'medium' end
$$;

create function public.save_fraud_rules(p_rules jsonb) returns public.fraud_settings
language plpgsql security definer set search_path = public as $$
declare n public.fraud_settings; result public.fraud_settings;
begin
  select * into n from public.fraud_settings;
  n := jsonb_populate_record(n, p_rules);
  update public.fraud_settings f set
    new_device_on = n.new_device_on, new_device_hours = n.new_device_hours,
    velocity_on = n.velocity_on, velocity_minutes = n.velocity_minutes,
    unusual_on = n.unusual_on, unusual_multiple = n.unusual_multiple,
    unusual_min_history = n.unusual_min_history,
    near_limit_on = n.near_limit_on, near_limit_percent = n.near_limit_percent,
    odd_hour_on = n.odd_hour_on, odd_start = n.odd_start, odd_end = n.odd_end,
    hold_at = n.hold_at, updated_at = now()
  where f.id = 1
  returning f.* into result;
  return result;
end $$;

revoke execute on function public.save_fraud_rules(jsonb) from public;
grant execute on function public.save_fraud_rules(jsonb) to anon, authenticated;

-- What a set of rules would have done on past withdrawals. Writes nothing.
-- Same signals as fraud_signals(), computed in one pass; p_rules overrides saved settings.
create function public.preview_fraud_rules(p_rules jsonb default '{}')
returns table (fraud_withdrawals bigint, fraud_held bigint, fraud_alerted bigint, fraud_missed bigint,
               fraud_amount numeric, fraud_amount_held numeric,
               honest_withdrawals bigint, honest_held bigint, honest_alerted bigint)
language sql stable set search_path = public as $$
  with s as (
    select (jsonb_populate_record(f, p_rules)).* from public.fraud_settings f
  ),
  h as (
    select w.id, w.amount, w.requested_at, w.device_id,
           min(w.requested_at) filter (where w.device_id is not null) over (partition by w.client_id) as first_device_at,
           min(w.requested_at) over (partition by w.client_id, w.device_id) as first_this_device_at,
           lag(w.requested_at) over (partition by w.client_id order by w.requested_at, w.id) as previous_at,
           avg(w.amount) filter (where w.status in ('approved', 'approved_over_limit')) over prior_30d as avg_amount,
           count(*) filter (where w.status in ('approved', 'approved_over_limit')) over prior_30d as n
    from public.withdrawal_attempts w
    where not w.is_live and w.status <> 'declined_other'
    window prior_30d as (partition by w.client_id order by w.requested_at
                         range between interval '30 days' preceding and current row exclude current row)
  ),
  scored as (
    select h.id,
           coalesce((s.new_device_on and h.device_id is not null
             and h.first_device_at < h.requested_at - make_interval(hours => s.new_device_hours)
             and h.first_this_device_at >= h.requested_at - make_interval(hours => s.new_device_hours))::int, 0)
         + coalesce((s.velocity_on
             and h.previous_at >= h.requested_at - make_interval(mins => s.velocity_minutes))::int, 0)
         + coalesce((s.unusual_on and h.n >= s.unusual_min_history
             and h.amount > s.unusual_multiple * h.avg_amount)::int, 0)
         + coalesce((s.near_limit_on and h.amount >= s.near_limit_percent / 100.0 *
             case when (h.requested_at at time zone 'UTC')::date < p.effective_date
                  then p.old_limit else p.new_limit end)::int, 0)
         + coalesce((s.odd_hour_on and public.in_hours(
             extract(hour from h.requested_at at time zone 'UTC')::int, s.odd_start, s.odd_end))::int, 0) as signs,
           s.hold_at
    from h cross join s cross join public.policy p
  )
  select count(*) filter (where f.id is not null),
         count(*) filter (where f.id is not null and x.signs >= x.hold_at),
         count(*) filter (where f.id is not null and x.signs > 0 and x.signs < x.hold_at),
         count(*) filter (where f.id is not null and x.signs = 0),
         coalesce(sum(f.loss_amount), 0),
         coalesce(sum(f.loss_amount) filter (where x.signs >= x.hold_at), 0),
         count(*) filter (where f.id is null),
         count(*) filter (where f.id is null and x.signs >= x.hold_at),
         count(*) filter (where f.id is null and x.signs > 0 and x.signs < x.hold_at)
  from scored x
  left join public.fraud_cases f on f.withdrawal_id = x.id
$$;

grant execute on function public.preview_fraud_rules(jsonb) to anon, authenticated;
