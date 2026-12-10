-- Alerts in the 30 days before and after the limit change, for side-by-side 3D graphs.
-- History starts 30 days before the change, so "before" has no full 30-day lookback.
-- To compare like with like, both periods count only earlier withdrawals in the same period.

create view public.alert_periods with (security_invoker = true) as
with history as (
  select w.*, d.day,
         case when d.day < p.effective_date then 'before' else 'after' end as period
  from public.withdrawal_attempts w
  cross join public.policy p
  cross join lateral (select (w.requested_at at time zone 'UTC')::date as day) d
  where w.status <> 'declined_other'
    and d.day >= p.effective_date - 30 and d.day < p.effective_date + 30
),
counted as (
  select h.*,
         count(*) over earlier as txns_30d,
         count(*) filter (where h.risk_level in ('medium', 'high')) over earlier as prior_alerts
  from history h
  window earlier as (partition by h.client_id, h.period order by h.requested_at
                     rows between unbounded preceding and 1 preceding)
)
select h.period, h.id, h.client_id, c.name as client_name, c.country,
       round((h.day - c.joined_at) / 365.25, 2) as tenure_years,
       h.amount, h.txns_30d, h.prior_alerts, h.ip_address,
       h.risk_level, h.status, h.signals, h.requested_at,
       exists (select 1 from public.fraud_cases f where f.withdrawal_id = h.id) as confirmed_fraud
from counted h
join public.clients c on c.id = h.client_id
where h.risk_level in ('medium', 'high');

grant select on public.alert_periods to anon, authenticated;
