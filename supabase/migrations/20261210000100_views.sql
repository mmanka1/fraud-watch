-- Client policy impact: views. Everything is computed from raw events.
-- "before" = the 30 days before policy.effective_date, "after" = the 30 days from it.

create function public.tenure_band(joined date, at_date date) returns text
language sql immutable as $$
  select case
    when at_date - joined < 365  then '<1y'
    when at_date - joined < 1095 then '1-3y'
    when at_date - joined < 3650 then '3-10y'
    else '10y+'
  end
$$;

-- Affected = bumped against the old limit before the change.
-- Confirmed-fraud withdrawals don't count: a fraudster was constrained, not the client.
create view public.client_cohorts with (security_invoker = true) as
with recent as (
  select w.client_id, w.amount, w.status, p.old_limit,
         (w.requested_at at time zone 'UTC')::date as day
  from public.withdrawal_attempts w
  cross join public.policy p
  where (w.requested_at at time zone 'UTC')::date >= p.effective_date - 30
    and (w.requested_at at time zone 'UTC')::date <  p.effective_date
    and not exists (select 1 from public.fraud_cases f where f.withdrawal_id = w.id)
),
constrained as (
  select client_id from recent
  where status = 'approved_over_limit' or amount >= 0.9 * old_limit
  union
  -- or split one large withdrawal across a day to stay under the limit
  select client_id from recent
  where status <> 'declined_other'
  group by client_id, day, old_limit
  having count(*) >= 2 and sum(amount) > old_limit
)
select c.id as client_id,
       case when x.client_id is not null then 'affected' else 'unaffected' end as cohort,
       c.segment, c.joined_at, c.closed_at, c.opening_balance
from public.clients c
left join constrained x on x.client_id = c.id;

create view public.withdrawals_enriched with (security_invoker = true) as
select w.id, w.client_id, cc.cohort, w.amount, w.requested_at, d.day,
       case when d.day < p.effective_date then 'before' else 'after' end as period,
       w.status, w.status <> 'declined_other' as is_approved, w.channel, w.fine_charged
from public.withdrawal_attempts w
join public.client_cohorts cc on cc.client_id = w.client_id
cross join public.policy p
cross join lateral (select (w.requested_at at time zone 'UTC')::date as day) d
where d.day >= p.effective_date - 30 and d.day < p.effective_date + 30;

-- Flags are derived, never stored. fraud_cases is only used to grade them.
create view public.fraud_flags with (security_invoker = true) as
with history as (
  select w.id, w.client_id, w.amount, w.requested_at,
         avg(w.amount) over prior_30d as avg_prior,
         count(*)      over prior_30d as n_prior,
         count(*)      over last_24h  as n_24h
  from public.withdrawal_attempts w
  where w.status <> 'declined_other'
  window
    prior_30d as (partition by w.client_id order by w.requested_at
                  range between interval '30 days' preceding and current row exclude current row),
    last_24h  as (partition by w.client_id order by w.requested_at
                  range between interval '24 hours' preceding and current row)
),
ruled as (
  select h.id, h.client_id, h.amount, h.requested_at,
         array_remove(array[
           case when h.n_prior >= 3 and h.amount > 3 * h.avg_prior then 'unusual_amount' end,
           case when h.n_24h >= 3 then 'velocity' end,
           case when (h.requested_at at time zone 'UTC')::date - c.joined_at < 90
                 and h.amount > 0.5 * p.old_limit then 'new_client' end,
           case when exists (
                  select 1 from public.contributions k
                  where k.client_id = h.client_id
                    and k.contributed_at >  h.requested_at - interval '48 hours'
                    and k.contributed_at <= h.requested_at
                    and k.amount >= 0.5 * p.old_limit
                    and h.amount >= 0.8 * k.amount
                ) then 'pass_through' end
         ], null) as rules_hit
  from history h
  join public.clients c on c.id = h.client_id
  cross join public.policy p
)
select r.id as withdrawal_id, r.client_id, r.requested_at as flagged_at, r.amount,
       r.rules_hit,
       case when cardinality(r.rules_hit) >= 2 then 'high' else 'medium' end as risk,
       case when f.id is not null then 'true_positive' else 'false_positive' end as outcome
from ruled r
left join public.fraud_cases f on f.withdrawal_id = r.id
where cardinality(r.rules_hit) > 0;

create view public.daily_client_metrics with (security_invoker = true) as
with spine as (
  select g::date as day, c.cohort,
         case when g::date < p.effective_date then 'before' else 'after' end as period
  from public.policy p
  cross join lateral generate_series(p.effective_date - 30, p.effective_date + 29, interval '1 day') g
  cross join (values ('affected'), ('unaffected')) c(cohort)
),
w as (
  select day, cohort,
         count(*) as attempts,
         count(*) filter (where is_approved) as approved_count,
         count(*) filter (where status = 'approved_over_limit') as over_limit_count,
         count(*) filter (where fine_charged > 0) as fine_count,
         sum(fine_charged) as fine_revenue,
         count(distinct client_id) filter (where is_approved) as active_clients,
         sum(amount) filter (where is_approved) as approved_outflow
  from public.withdrawals_enriched
  group by day, cohort
),
splits as (
  select s.day, s.cohort, count(*) as split_client_days
  from (
    select e.day, e.cohort, e.client_id
    from public.withdrawals_enriched e
    cross join public.policy p
    where e.is_approved
    group by e.day, e.cohort, e.client_id, p.old_limit
    having count(*) >= 2 and sum(e.amount) > p.old_limit
  ) s
  group by s.day, s.cohort
),
t as (
  select (s.created_at at time zone 'UTC')::date as day, cc.cohort, count(*) as limit_tickets
  from public.support_tickets s
  join public.client_cohorts cc using (client_id)
  where s.category = 'limit'
  group by 1, 2
),
f as (
  select (ff.flagged_at at time zone 'UTC')::date as day, cc.cohort,
         count(*) as fraud_flags,
         count(*) filter (where ff.outcome = 'false_positive') as false_positive_flags
  from public.fraud_flags ff
  join public.client_cohorts cc using (client_id)
  group by 1, 2
),
loss as (
  select e.day, e.cohort, sum(fc.loss_amount) as confirmed_fraud_loss
  from public.fraud_cases fc
  join public.withdrawals_enriched e on e.id = fc.withdrawal_id
  group by e.day, e.cohort
)
select s.day, s.cohort, s.period,
       coalesce(w.attempts, 0) as attempts,
       coalesce(w.approved_count, 0) as approved_count,
       coalesce(w.over_limit_count, 0) as over_limit_count,
       round(coalesce(w.over_limit_count, 0)::numeric / nullif(w.attempts, 0), 4) as over_limit_rate,
       coalesce(w.fine_count, 0) as fine_count,
       coalesce(w.fine_revenue, 0) as fine_revenue,
       round(w.approved_outflow / nullif(w.approved_count, 0), 2) as avg_approved_withdrawal,
       round(w.approved_count::numeric / nullif(w.active_clients, 0), 2) as withdrawals_per_active_client,
       coalesce(splits.split_client_days, 0) as split_client_days,
       coalesce(w.approved_outflow, 0) as approved_outflow,
       coalesce(t.limit_tickets, 0) as limit_tickets,
       coalesce(f.fraud_flags, 0) as fraud_flags,
       coalesce(f.false_positive_flags, 0) as false_positive_flags,
       coalesce(loss.confirmed_fraud_loss, 0) as confirmed_fraud_loss
from spine s
left join w      using (day, cohort)
left join splits using (day, cohort)
left join t      using (day, cohort)
left join f      using (day, cohort)
left join loss   using (day, cohort);

-- Weeks are aligned to the policy date so no week mixes before and after.
create view public.withdrawal_size_distribution with (security_invoker = true) as
select p.effective_date + (floor((e.day - p.effective_date) / 7.0) * 7)::int as week_start,
       e.period, e.cohort,
       case when e.amount < 1000   then '1: under $1k'
            when e.amount <= 5000  then '2: $1k-5k'
            when e.amount <= 10000 then '3: $5k-10k'
            else '4: over $10k' end as size_band,
       count(*) as approved_count,
       sum(e.amount) as approved_total,
       count(distinct e.day) as days_with_data
from public.withdrawals_enriched e
cross join public.policy p
where e.is_approved
group by 1, 2, 3, 4;

-- Deposit base = opening balances + contributions - withdrawals - fines - balances of closed accounts.
create view public.daily_liquidity with (security_invoker = true) as
with spine as (
  select g::date as day, c.cohort,
         case when g::date < p.effective_date then 'before' else 'after' end as period
  from public.policy p
  cross join lateral generate_series(p.effective_date - 30, p.effective_date + 29, interval '1 day') g
  cross join (values ('affected'), ('unaffected')) c(cohort)
),
inflow as (
  select (k.contributed_at at time zone 'UTC')::date as day, cc.cohort,
         sum(k.amount) as contributions_in, avg(k.amount) as avg_contribution
  from public.contributions k
  join public.client_cohorts cc using (client_id)
  group by 1, 2
),
outflow as (
  select day, cohort, sum(amount) as withdrawals_out, sum(fine_charged) as fines
  from public.withdrawals_enriched
  where is_approved
  group by day, cohort
),
closures as (
  select cc.closed_at as day, cc.cohort,
         sum(greatest(0,
           cc.opening_balance
           + coalesce((select sum(k.amount) from public.contributions k
                       where k.client_id = cc.client_id), 0)
           - coalesce((select sum(w.amount + w.fine_charged) from public.withdrawal_attempts w
                       where w.client_id = cc.client_id and w.status <> 'declined_other'), 0)
         )) as closed_balances
  from public.client_cohorts cc
  where cc.closed_at is not null
  group by 1, 2
),
opening as (
  select cohort, sum(opening_balance) as opening_balance
  from public.client_cohorts
  group by cohort
),
base as (
  select s.day, s.cohort, s.period,
         coalesce(i.contributions_in, 0) as contributions_in,
         coalesce(o.withdrawals_out, 0) as withdrawals_out,
         coalesce(o.fines, 0) as fines,
         coalesce(c.closed_balances, 0) as closed_balances,
         round(i.avg_contribution, 2) as avg_contribution,
         coalesce(i.contributions_in, 0) - coalesce(o.withdrawals_out, 0) - coalesce(o.fines, 0) as net_flow,
         op.opening_balance
  from spine s
  join opening op using (cohort)
  left join inflow  i using (day, cohort)
  left join outflow o using (day, cohort)
  left join closures c using (day, cohort)
),
running as (
  select base.*,
         opening_balance
         + sum(net_flow - closed_balances) over (partition by cohort order by day) as deposit_base
  from base
),
bank as (
  select day, sum(deposit_base) as bank_deposit_base
  from running
  group by day
)
select r.day, r.cohort, r.period, r.contributions_in, r.withdrawals_out, r.fines,
       r.closed_balances, r.net_flow, r.avg_contribution, r.deposit_base,
       bank.bank_deposit_base,
       round(bp.loan_book_total / nullif(bank.bank_deposit_base, 0), 4) as loan_to_deposit_ratio,
       bp.target_ldr
from running r
join bank using (day)
cross join public.bank_position bp;

-- Weekly satisfaction by cohort and tenure at the time of the event.
create view public.client_satisfaction with (security_invoker = true) as
with weeks as (
  select g::date as week_start,
         least(g::date + 6, p.effective_date + 29) as week_end,
         p.effective_date - 30 as first_day
  from public.policy p
  cross join lateral generate_series(p.effective_date - 35, p.effective_date + 28, interval '7 days') g
),
events as (
  select client_id, (created_at at time zone 'UTC')::date as day, 'ticket' as kind,
         frustration_score, false as escalated
  from public.support_tickets
  union all
  select client_id, (created_at at time zone 'UTC')::date, 'complaint',
         frustration_score, escalated
  from public.complaints
),
weekly as (
  select w.week_start, cc.cohort, public.tenure_band(cc.joined_at, e.day) as tenure,
         count(*) filter (where e.kind = 'ticket') as tickets,
         count(*) filter (where e.kind = 'complaint') as complaints,
         round(avg(e.frustration_score), 2) as avg_frustration,
         count(*) filter (where e.escalated) as escalations
  from weeks w
  join events e on e.day between greatest(w.week_start, w.first_day) and w.week_end
  join public.client_cohorts cc using (client_id)
  group by 1, 2, 3
),
at_risk as (
  select w.week_start, cc.cohort, public.tenure_band(cc.joined_at, w.week_end) as tenure,
         count(distinct e.client_id) as at_risk_clients
  from weeks w
  join events e on e.day > w.week_end - 14 and e.day <= w.week_end and e.frustration_score >= 4
  join public.client_cohorts cc using (client_id)
  where cc.closed_at is null or cc.closed_at > w.week_end
  group by 1, 2, 3
),
closed as (
  select w.week_start, cc.cohort, public.tenure_band(cc.joined_at, cc.closed_at) as tenure,
         count(*) as closures
  from weeks w
  join public.client_cohorts cc
    on cc.closed_at between greatest(w.week_start, w.first_day) and w.week_end
  group by 1, 2, 3
),
keys as (
  select week_start, cohort, tenure from weekly
  union select week_start, cohort, tenure from at_risk
  union select week_start, cohort, tenure from closed
)
select k.week_start,
       case when k.week_start < p.effective_date then 'before' else 'after' end as period,
       k.cohort, k.tenure,
       coalesce(weekly.tickets, 0) as tickets,
       coalesce(weekly.complaints, 0) as complaints,
       weekly.avg_frustration,
       coalesce(weekly.escalations, 0) as escalations,
       coalesce(at_risk.at_risk_clients, 0) as at_risk_clients,
       coalesce(closed.closures, 0) as closures
from keys k
cross join public.policy p
left join weekly  using (week_start, cohort, tenure)
left join at_risk using (week_start, cohort, tenure)
left join closed  using (week_start, cohort, tenure);

-- One row per metric: before / after for each cohort.
-- net_effect_pts = affected % change minus unaffected % change.
create view public.impact_summary with (security_invoker = true) as
with groups as (
  select c.cohort, pr.period,
         case pr.period when 'before' then p.effective_date - 30 else p.effective_date end as from_day,
         case pr.period when 'before' then p.effective_date - 1 else p.effective_date + 29 end as to_day
  from public.policy p
  cross join (values ('affected'), ('unaffected')) c(cohort)
  cross join (values ('before'), ('after')) pr(period)
),
cc as materialized (
  select client_id, cohort, closed_at from public.client_cohorts
),
w as (
  select cohort, period,
         count(*) as attempts,
         count(*) filter (where is_approved) as approved,
         count(*) filter (where status = 'approved_over_limit') as over_limit,
         count(*) filter (where fine_charged > 0) as fines,
         sum(fine_charged) as fine_revenue,
         sum(amount) filter (where is_approved) as outflow,
         count(distinct client_id) filter (where is_approved) as active
  from public.withdrawals_enriched
  group by cohort, period
),
l as (
  select dl.cohort, dl.period,
         sum(dl.contributions_in) as inflow,
         sum(dl.net_flow) as net_flow,
         max(dl.deposit_base) filter (where dl.day = g.to_day) as deposit_base
  from public.daily_liquidity dl
  join groups g using (cohort, period)
  group by dl.cohort, dl.period
),
k as (
  select g.cohort, g.period, avg(x.amount) as avg_contribution
  from public.contributions x
  join cc using (client_id)
  join groups g on g.cohort = cc.cohort
   and (x.contributed_at at time zone 'UTC')::date between g.from_day and g.to_day
  group by g.cohort, g.period
),
d as (
  select cohort, period,
         sum(split_client_days) as splits,
         sum(limit_tickets) as limit_tickets,
         sum(fraud_flags) as flags,
         sum(false_positive_flags) as false_flags,
         sum(confirmed_fraud_loss) as fraud_loss
  from public.daily_client_metrics
  group by cohort, period
),
t as (
  select g.cohort, g.period, count(*) as tickets, avg(x.frustration_score) as ticket_frustration
  from public.support_tickets x
  join cc using (client_id)
  join groups g on g.cohort = cc.cohort
   and (x.created_at at time zone 'UTC')::date between g.from_day and g.to_day
  group by g.cohort, g.period
),
cp as (
  select g.cohort, g.period, count(*) as complaints
  from public.complaints x
  join cc using (client_id)
  join groups g on g.cohort = cc.cohort
   and (x.created_at at time zone 'UTC')::date between g.from_day and g.to_day
  group by g.cohort, g.period
),
cl as (
  select g.cohort, g.period, count(*) as closures
  from cc
  join groups g on g.cohort = cc.cohort and cc.closed_at between g.from_day and g.to_day
  group by g.cohort, g.period
),
r as (
  -- share of confirmed fraud that at least one rule flagged
  select e.cohort, e.period, count(ff.withdrawal_id)::numeric / count(*) as recall
  from public.fraud_cases fc
  join public.withdrawals_enriched e on e.id = fc.withdrawal_id
  left join public.fraud_flags ff on ff.withdrawal_id = fc.withdrawal_id
  group by e.cohort, e.period
),
long as (
  select g.cohort, g.period, m.sort, m.metric, m.value
  from groups g
  left join w  using (cohort, period)
  left join l  using (cohort, period)
  left join k  using (cohort, period)
  left join d  using (cohort, period)
  left join t  using (cohort, period)
  left join cp using (cohort, period)
  left join cl using (cohort, period)
  left join r  using (cohort, period)
  cross join lateral (values
    ( 1, 'over_limit_rate',               w.over_limit::numeric / nullif(w.attempts, 0)),
    ( 2, 'fine_count',                    coalesce(w.fines, 0)::numeric),
    ( 3, 'fine_revenue',                  w.fine_revenue),
    ( 4, 'withdrawal_count',              w.approved::numeric),
    ( 5, 'avg_withdrawal',                w.outflow / nullif(w.approved, 0)),
    ( 6, 'withdrawals_per_active_client', w.approved::numeric / nullif(w.active, 0)),
    ( 7, 'split_client_days',             d.splits::numeric),
    ( 8, 'withdrawal_outflow',            w.outflow),
    ( 9, 'contribution_inflow',           l.inflow),
    (10, 'avg_contribution',              k.avg_contribution),
    (11, 'net_flow',                      l.net_flow),
    (12, 'deposit_base_end',              l.deposit_base),
    (13, 'limit_tickets',                 d.limit_tickets::numeric),
    (14, 'support_tickets',               coalesce(t.tickets, 0)::numeric),
    (15, 'avg_ticket_frustration',        t.ticket_frustration),
    (16, 'complaints',                    coalesce(cp.complaints, 0)::numeric),
    (17, 'account_closures',              coalesce(cl.closures, 0)::numeric),
    (18, 'fraud_flags',                   d.flags::numeric),
    (19, 'false_positive_flags',          d.false_flags::numeric),
    (20, 'confirmed_fraud_loss',          d.fraud_loss),
    (21, 'fraud_rule_recall',             r.recall)
  ) m(sort, metric, value)
),
pivot as (
  select sort, metric,
         max(value) filter (where cohort = 'affected'   and period = 'before') as affected_before,
         max(value) filter (where cohort = 'affected'   and period = 'after')  as affected_after,
         max(value) filter (where cohort = 'unaffected' and period = 'before') as unaffected_before,
         max(value) filter (where cohort = 'unaffected' and period = 'after')  as unaffected_after
  from long
  group by sort, metric
),
changes as (
  select pivot.*,
         100 * (affected_after - affected_before) / nullif(abs(affected_before), 0) as affected_pct,
         100 * (unaffected_after - unaffected_before) / nullif(abs(unaffected_before), 0) as unaffected_pct
  from pivot
)
select sort, metric,
       round(affected_before, 4) as affected_before,
       round(affected_after, 4) as affected_after,
       round(affected_pct, 1) as affected_pct_change,
       round(unaffected_before, 4) as unaffected_before,
       round(unaffected_after, 4) as unaffected_after,
       round(unaffected_pct, 1) as unaffected_pct_change,
       round(affected_pct - unaffected_pct, 1) as net_effect_pts
from changes
order by sort;

-- The headline, for affected clients: did the bank come out ahead?
-- retained_value is deposits kept, not income; show it beside fine revenue lost.
create view public.net_impact with (security_invoker = true) as
with s as (
  select metric, affected_before as b, affected_after as a
  from public.impact_summary
),
m as (
  select max(a - b) filter (where metric = 'contribution_inflow') as delta_contributions,
         max(a - b) filter (where metric = 'withdrawal_outflow') as delta_withdrawals,
         max(a - b) filter (where metric = 'fine_revenue') as delta_fine_revenue,
         max(b - a) filter (where metric = 'account_closures') as closures_avoided
  from s
),
closing as (
  -- average balance, at closure, of affected clients who left
  select coalesce(avg(greatest(0,
           cc.opening_balance
           + coalesce((select sum(k.amount) from public.contributions k
                       where k.client_id = cc.client_id), 0)
           - coalesce((select sum(w.amount + w.fine_charged) from public.withdrawal_attempts w
                       where w.client_id = cc.client_id and w.status <> 'declined_other'), 0)
         )), 0) as avg_closing_balance
  from public.client_cohorts cc
  where cc.cohort = 'affected' and cc.closed_at is not null
),
ldr as (
  select max(l.loan_to_deposit_ratio) filter (where l.day = p.effective_date - 1) as ldr_before,
         max(l.loan_to_deposit_ratio) filter (where l.day = p.effective_date + 29) as ldr_after,
         max(l.target_ldr) as target_ldr
  from public.daily_liquidity l
  cross join public.policy p
)
select m.delta_contributions,
       m.delta_withdrawals,
       m.delta_fine_revenue,
       m.delta_contributions - m.delta_withdrawals - m.delta_fine_revenue as deposit_flow_change,
       ldr.ldr_before, ldr.ldr_after, ldr.target_ldr,
       m.closures_avoided,
       round(closing.avg_closing_balance, 2) as avg_closing_balance,
       round(m.closures_avoided * closing.avg_closing_balance, 2) as retained_value
from m, closing, ldr;

grant select on public.client_cohorts, public.withdrawals_enriched, public.fraud_flags,
  public.daily_client_metrics, public.withdrawal_size_distribution, public.daily_liquidity,
  public.client_satisfaction, public.impact_summary, public.net_impact
  to anon, authenticated;
