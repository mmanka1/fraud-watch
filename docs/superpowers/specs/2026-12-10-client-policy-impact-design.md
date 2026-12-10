# Client Policy Impact — Supabase Design (short)

Date: 2026-12-10 · Context: 90-minute Supabase hackathon

## Intent
Show, with data, how one financial policy — raising the client withdrawal limit
from $5,000 to $10,000 — changed client behavior and risk. The demo must make
the case that the change came from the policy, not general noise.

## Goals
- Store raw client activity around the policy date in Supabase.
- Split clients into **affected** (constrained by the old limit) and
  **unaffected**, derived from the data itself.
- Compute client-side impact metrics per day and before/after, per cohort.
- Expose everything through Supabase views so any dashboard can read it later.

## Non-goals
- Other policies or a generic policy engine (pitch as "next").
- Internal/team/department impact.
- Auth, roles, data-entry UI, real data ingestion.
- Statistical significance testing.
- Dashboard/frontend tooling (decided later).

## Anti-goals
- Hand-typed metric numbers: every metric must be computed from raw events.
- Random-looking seed data with no visible story.

## Approaches considered
- **A. Raw events + plain SQL views — chosen.** Zero refresh logic, always
  consistent with seed data, fast enough at demo scale (<1M rows).
- B. Raw events + materialized rollups — production path; extra refresh step
  not worth it in 90 min.
- C. Seed daily aggregates directly — fastest but fake; loses drill-down and
  the data-derived cohort split.

## Schema (tables)
- `policy` — id, name, old_limit (5000), new_limit (10000), effective_date,
  over_limit_fee (flat $50 per over-limit withdrawal, unchanged by the policy).
  One row; views read limits and dates from it instead of hard-coding them.
- `clients` — id, segment (`retail` | `premium` | `business`), joined_at
  (drives tenure; seeded across 0–20 years), closed_at (nullable; account
  closure = churn), opening_balance (balance at the start of the 60-day
  window). Tenure is stored once here and computed at event time in views,
  not copied onto tickets/complaints.
- `contributions` — id, client_id, amount, contributed_at,
  type (`deposit` | `payroll` | `transfer_in`).
- `bank_position` — single row: loan_book_total (fixed), target_ldr
  (e.g. 0.85). Loans are not modeled beyond this one number.
- `withdrawal_attempts` — id, client_id, amount, requested_at,
  status (`approved` | `approved_over_limit` | `declined_other`),
  channel (`app` | `branch` | `atm`), fine_charged (the fine actually charged on this withdrawal: 0, or over_limit_fee when
  the amount exceeds the limit in force that day). Over-limit withdrawals
  are processed and fined, not blocked.
- `support_tickets` — id, client_id, created_at,
  category (`limit` | `fraud` | `other`), frustration_score (1–5).
- `complaints` — id, client_id, created_at,
  category (`limit` | `fees` | `service` | `other`), channel,
  frustration_score (1–5), escalated, resolved_at. Kept separate from
  tickets: a ticket asks for help, a complaint records dissatisfaction.
- `fraud_cases` — id, withdrawal_id (unique), confirmed_at, loss_amount.
  Ground truth: analyst-confirmed fraud (seeded). Flags themselves are NOT
  stored; they are derived in the `fraud_flags` view.

### ER diagram
```mermaid
erDiagram
  CLIENTS ||--o{ WITHDRAWAL_ATTEMPTS : makes
  CLIENTS ||--o{ CONTRIBUTIONS : makes
  CLIENTS ||--o{ SUPPORT_TICKETS : opens
  CLIENTS ||--o{ COMPLAINTS : files
  WITHDRAWAL_ATTEMPTS ||--o| FRAUD_CASES : "confirmed as"
```
`policy` and `bank_position` are single-row settings tables with no foreign
keys; views read them directly.

## Views
- `client_cohorts` — a client is **affected** if, in the 30 days before the
  effective date, they had an `approved_over_limit` withdrawal or an attempt
  ≥ 90% of `old_limit`, or split withdrawals totaling > `old_limit` in one
  day; otherwise **unaffected**.
- `fraud_flags` — one row per flagged withdrawal, derived by rules across
  tables:
  1. Unusual amount: > 3× the client's trailing 30-day avg approved
     withdrawal (`withdrawal_attempts`).
  2. Velocity: 3+ withdrawals by the client within 24h
     (`withdrawal_attempts`).
  3. New client: tenure < 90 days and amount > 50% of `old_limit`
     (`clients`, `policy`).
  4. Pass-through: withdrawal ≥ 80% of a contribution received in the
     prior 48h (`contributions`).
  Columns: withdrawal_id, client_id, flagged_at, rules_hit (array),
  risk (`medium` = 1 rule, `high` = 2+), outcome (`true_positive` if a
  `fraud_cases` row exists, else `false_positive`). Missed fraud =
  `fraud_cases` with no flag; reported in `impact_summary` as rule recall.
- `daily_client_metrics` — per day × cohort: attempts, over-limit rate,
  fine count, fine revenue,
  avg approved withdrawal, withdrawals per active client, split-withdrawal
  client-days (2+ approved withdrawals in a day totaling > old_limit),
  approved outflow, limit-category tickets, fraud flags (from the view),
  false-positive flags, confirmed fraud loss.
- `withdrawal_size_distribution` — per week × cohort × size band
  (<$1k, $1–5k, $5–10k): approved count and total. Shows mass moving into
  the new top band.
- `daily_liquidity` — per day × cohort: contributions in, approved
  withdrawals out, net flow, avg contribution size, running deposit base
  (opening balances + contributions − withdrawals − fines); plus a bank-wide
  loan-to-deposit ratio (loan_book_total ÷ total deposit base) vs target_ldr.
- `client_satisfaction` — per week × cohort × tenure band (<1y, 1–3y,
  3–10y, 10y+; tenure computed at event time): ticket count, complaint
  count, avg frustration, escalations, at-risk clients (frustration 4–5
  in the last 14 days, account still open), closures.
- `impact_summary` — per cohort × metric (now including avg contribution,
  net flow, deposit base, over-limit rate, fine revenue); plus a bank-level
  **net impact** row for the affected cohort: Δ contributions − Δ withdrawals
  − Δ fine revenue = Δ deposit base, and the resulting loan-to-deposit ratio;
  plus **retained value** = closures avoided × avg balance of closing
  clients, so short-term cost and retention benefit share one unit ($).
  A net-negative cost can still be a net win once retention is counted.
  The analysis must not assume the direction of the effect.
  `impact_summary` shows each metric's 30-day before value, 30-day after
  value and % change per cohort, plus a **net effect** column (affected %
  change minus unaffected % change) as the headline number.
- Built as: bank-level net impact lives in its own one-row `net_impact` view,
  and `withdrawals_enriched` is a drill-down view (withdrawal + cohort +
  before/after).

## Seed data (pure SQL, `generate_series`)
- ~2,000 clients, ~20% heavy withdrawers; 60 days of activity, policy
  effective date = `current_date - 30` so the demo always looks current.
- Built-in story after the policy date, for heavy withdrawers only:
  over-limit withdrawals and fines → near zero (bank loses fee revenue —
  a trade-off to call out); split withdrawals (a fine-avoidance tactic) drop; avg withdrawal size rises,
  frequency falls; limit tickets drop; fraud flags and outflows rise modestly
  (the trade-off). Unaffected clients stay flat apart from noise.
- The policy's effect on liquidity is genuinely uncertain: easier access may
  raise withdrawals, but may also raise contributions (clients consolidate
  money where they can reach it). The seed must not hard-code the answer.
- Scenario knobs at the top of the seed SQL drive the affected cohort's
  post-policy behavior: `withdrawal_uplift` (e.g. +40%),
  `contribution_uplift` (e.g. +25%), `fine_avoidance` (how far over-limit
  and split behavior drops), `frustration_drop` (how much ticket/complaint
  volume and frustration fall). Closure probability rises with recent
  frustration and is higher for short-tenure clients. Rerunning with different values produces a
  different net outcome; the demo can show contrasting scenarios to prove
  the views measure rather than narrate.

## Access
Seeded data is synthetic. Enable RLS on tables with anon read-only policies;
views use `security_invoker` so the auto-generated API serves them.

## Left to the builder
Exact noise levels and effect sizes (tune until the story reads clearly),
indexes, file layout of migration vs. seed SQL.
