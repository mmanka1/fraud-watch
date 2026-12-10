-- 3D alert map: client country (shown, never used for scoring) and one row per alert.

alter table public.clients add column country text;

-- Alerts since the policy date, so each one has a full 30 days of history behind it.
create view public.alert_points with (security_invoker = true) as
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
       exists (select 1 from public.fraud_cases f where f.withdrawal_id = h.id) as confirmed_fraud
from history h
join public.clients c on c.id = h.client_id
cross join public.policy p
where h.risk_level in ('medium', 'high')
  and h.requested_at >= p.effective_date;

grant select on public.alert_points to anon, authenticated;
