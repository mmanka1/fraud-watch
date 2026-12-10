# Live Fraud Holds — Design (short)

Date: 2026-12-10 · Approved by user in chat.

## Intent
Catch likely fraud as a withdrawal is requested, and stop money moving before a
burst escalates.

## Behaviour
A Postgres `before insert` trigger on `withdrawal_attempts` scores each row.

| Signal | Fires when |
|---|---|
| `new_device` | client has device history, and this device wasn't used by them more than 24h ago |
| `velocity` | another withdrawal by the client in the previous 30 minutes |
| `unusual_amount` | more than 3x the client's 30-day average (needs 3+ prior) |
| `near_limit` | at least 80% of the limit in force |
| `odd_hour` | 00:00–05:00 in the bank's time zone |

0 signals = low (approved) · 1 = medium (approved, alert) · 2+ = high (`held`).
An analyst releases a held withdrawal (approved) or rejects it (`blocked`).

## Approaches
- **Database trigger + Realtime — chosen.** Decides before the row is saved.
- Detect from a view: only finds fraud after the money has gone.
- Edge Function: extra service that a direct database write could skip.

## Scope
New page `dashboard/fraud.html`: live alert feed, Release/Block, simulate and
reset buttons, backtest scorecard. The policy dashboard was later removed; the
alert map shows before/after the limit change in 3D instead. Support
tickets, complaints and bank position play no part in scoring.

## Limits
- Release/Block/simulate are open to anyone with the page: local demo only.
- Seeded fraud carries these signals, so the scorecard shows the mechanism
  works, not real-world accuracy.

## Configurable rules (added)
`fraud_settings` (one row) switches each signal on or off, sets its threshold
and sets how many signs hold the money. `dashboard/rules.html` edits it through
`save_fraud_rules`; `preview_fraud_rules` shows the effect on past withdrawals
without re-scoring them. The table above gives the default values.
