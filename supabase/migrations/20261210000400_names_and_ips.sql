-- Names and IP addresses for searching the alert map. All made up; neither is used for scoring.

alter table public.clients add column name text;
alter table public.withdrawal_attempts add column ip_address text;

-- Usual device: the client's own address. Unknown device: one from a documentation range.
create function public.ip_for(p_client bigint, p_device text) returns text
language sql immutable as $$
  select case
    when p_device is null then null
    when p_device like 'unknown-%' then '203.0.113.' || (abs(hashtext(p_device) % 254) + 1)
    else '10.20.' || (p_client / 250) || '.' || (p_client % 250 + 1)
  end
$$;

create function public.fill_ip() returns trigger
language plpgsql set search_path = public as $$
begin
  new.ip_address := coalesce(new.ip_address, public.ip_for(new.client_id, new.device_id));
  return new;
end $$;

create trigger fill_ip before insert on public.withdrawal_attempts
for each row execute function public.fill_ip();

create or replace view public.alert_points with (security_invoker = true) as
with history as (
  select w.*,
         count(*) over prior_30d as txns_30d,
         count(*) filter (where w.risk_level in ('medium', 'high')) over prior_30d as prior_alerts
  from public.withdrawal_attempts w
  where w.status <> 'declined_other'
  window prior_30d as (partition by w.client_id order by w.requested_at
                       range between interval '30 days' preceding and current row exclude current row)
)
select h.id, h.client_id, c.country,
       round(((h.requested_at at time zone 'UTC')::date - c.joined_at) / 365.25, 2) as tenure_years,
       h.amount, h.txns_30d, h.prior_alerts,
       h.risk_level, h.status, h.signals, h.requested_at, h.is_live,
       exists (select 1 from public.fraud_cases f where f.withdrawal_id = h.id) as confirmed_fraud,
       c.name as client_name, h.ip_address
from history h
join public.clients c on c.id = h.client_id
cross join public.policy p
where h.risk_level in ('medium', 'high')
  and h.requested_at >= p.effective_date;
