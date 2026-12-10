-- Synthetic demo data. Safe to rerun: it wipes and rebuilds everything.
-- Change the knobs, rerun, and the views report a different outcome.

drop table if exists knobs, profile, grid;

create temp table knobs as
select 0.30::float8 as withdrawal_uplift,    -- how much more heavy withdrawers take out after
       0.28::float8 as contribution_uplift,  -- how much more they put in after
       0.85::float8 as fine_avoidance,       -- how far over-limit and split behavior drops
       0.60::float8 as frustration_drop,     -- how much complaint volume and frustration fall
       2.0::float8  as churn_sensitivity;    -- how readily frustrated clients close their account

select setseed(0.42);
set app.backfill = 'on';  -- history is loaded, not scored live

truncate public.fraud_cases, public.complaints, public.support_tickets, public.contributions,
         public.withdrawal_attempts, public.clients, public.policy, public.bank_position
  restart identity cascade;

insert into public.policy (id, name, old_limit, new_limit, effective_date, over_limit_fee)
values (1, 'Withdrawal limit increase', 5000, 10000, current_date - 30, 50);

-- 2,000 clients, every 5th one a heavy withdrawer. Heaviness is NOT stored:
-- the views have to work out who was affected from behavior alone.
create temp table profile as
select g as client_id, g % 5 = 0 as heavy from generate_series(1, 2000) g;

insert into public.clients (id, segment, joined_at, opening_balance)
select client_id,
       case when heavy then (case when r1 < 0.45 then 'premium' when r1 < 0.75 then 'business' else 'retail' end)
            else (case when r1 < 0.80 then 'retail' when r1 < 0.93 then 'premium' else 'business' end) end,
       current_date - 60 - floor(power(r2, 2) * 7200)::int,
       round((case when heavy then 50000 + r3 * 100000 else 3000 + r3 * 37000 end)::numeric, 2)
from (select p.*, random() r1, random() r2, random() r3 from profile p) x;

select setval(pg_get_serial_sequence('public.clients', 'id'), 2000);

insert into public.bank_position (id, loan_book_total, target_ldr)
select 1, round(0.78 * sum(opening_balance)), 0.85 from public.clients;

-- made-up countries, assigned independently of behavior (so they carry no real pattern)
update public.clients
set country = case when b < 50 then 'Canada' when b < 75 then 'United States'
                   when b < 87 then 'United Kingdom' when b < 94 then 'Germany' else 'India' end
from (select id, abs(hashtext('country:' || id)) % 100 as b from public.clients) x
where x.id = clients.id;

-- made-up names: 40 first x 50 last = one unique name per client
update public.clients
set name =
  (string_to_array('Ava,Liam,Noah,Mia,Olivia,Ethan,Sofia,Lucas,Amara,Mateo,Priya,Arjun,Chloe,Omar,Zara,Kenji,Elena,Marcus,Nadia,Theo,Isla,Diego,Leila,Felix,Hana,Jonah,Maya,Ravi,Clara,Andre,Yara,Owen,Ingrid,Samir,Lena,Kofi,Rosa,Ivan,Mei,Hugo', ','))[((id - 1) % 40)::int + 1]
  || ' ' ||
  (string_to_array('Adams,Baker,Chen,Diaz,Evans,Fischer,Garcia,Hughes,Ibrahim,Jensen,Kim,Lopez,Martin,Nguyen,Okafor,Patel,Quinn,Rossi,Singh,Tanaka,Usman,Vargas,Walsh,Xu,Young,Zhang,Brown,Clarke,Dubois,Eriksen,Fraser,Gupta,Haddad,Ito,Joshi,Kovac,Larsen,Moreau,Novak,Ortiz,Park,Reyes,Schmidt,Silva,Turner,Ueda,Vance,Weber,Yilmaz,Zimmer', ','))[((id - 1) / 40 % 50)::int + 1];

-- one row per client per day of the 60-day window
create temp table grid as
select p.client_id, p.heavy, current_date - 60 + d as day, d >= 30 as post
from profile p cross join generate_series(0, 59) d;

-- ---------- withdrawals: heavy withdrawers ----------
with need as materialized (
  select g.client_id, g.day, g.post, random() r_hit, random() r_amt, random() r_tail,
         random() r_avoid, random() r_split, random() r_parts, random() r_time
  from grid g where g.heavy
),
demand as (
  select n.client_id, n.day, n.post, n.r_avoid, n.r_split, n.r_parts, n.r_time,
         case
           when n.r_tail < 0.02 then 10500 + n.r_amt * 2500          -- rare very large need
           when n.post then (2000 + n.r_amt * 5500) * (1 + k.withdrawal_uplift) / 0.9
           else 2000 + n.r_amt * 5500
         end as raw_amount,
         k.fine_avoidance
  from need n cross join knobs k
  where n.r_hit < case when n.post then 0.198 else 0.22 end
),
shaped as (
  select d.*,
         -- after the change most people stay within the new limit
         case when post and raw_amount > 10000 and r_avoid < fine_avoidance then 10000
              else raw_amount end as amount,
         case when r_split < case when post then 0.35 * (1 - fine_avoidance) else 0.35 end
              then true else false end as wants_split
  from demand d
),
parts as (
  select s.client_id, s.day, s.post, s.r_time, i,
         s.amount / n.parts as amount
  from shaped s
  cross join lateral (
    select case
             when s.wants_split and s.amount > (case when s.post then 10000 else 5000 end)
                  or (s.wants_split and not s.post and s.amount > 4000)
             then case when s.amount / 2 > 5000 then 3 when s.r_parts < 0.25 then 3 else 2 end
             else 1
           end as parts
  ) n
  cross join lateral generate_series(1, n.parts) i
)
insert into public.withdrawal_attempts (client_id, amount, requested_at, status, channel, fine_charged)
select client_id,
       round(amount::numeric, 2),
       (day::timestamp at time zone 'UTC') + interval '8 hours'
         + r_time * interval '8 hours' + (i - 1) * interval '90 minutes',
       'approved',
       case when r_ch < 0.55 then 'app' when r_ch < 0.85 then 'branch' else 'atm' end,
       0
from (select p.*, random() r_ch from parts p) x;

-- ---------- withdrawals: everyone else (small, unaffected by the limit) ----------
insert into public.withdrawal_attempts (client_id, amount, requested_at, status, channel, fine_charged)
select client_id,
       round((40 + power(r_amt, 2) * 2200)::numeric, 2),
       (day::timestamp at time zone 'UTC') + interval '7 hours' + r_time * interval '14 hours',
       'approved',
       case when r_ch < 0.50 then 'atm' when r_ch < 0.90 then 'app' else 'branch' end,
       0
from (select g.client_id, g.day, random() r_hit, random() r_amt, random() r_time, random() r_ch
      from grid g where not g.heavy) x
where r_hit < 0.08;

-- a few ordinary declines
update public.withdrawal_attempts set status = 'declined_other' where random() < 0.02;

-- ---------- fraud: ground truth, injected independently of the detection rules ----------
create temp table fraud_new as
with picks as materialized (
  select 1 + floor(random() * 2000)::int as client_id, floor(random() * 60)::int as d,
         random() r_amt, random() r_time, random() r_burst
  from generate_series(1, 90)
)
select client_id, current_date - 60 + d as day,
       case when r_burst < 0.3 then 3 else 1 end as bursts,
       (case when d >= 30 then 10000 else 5000 end) * (0.55 + r_amt * 0.45) as amount,
       r_time
from picks;

with inserted as (
  insert into public.withdrawal_attempts (client_id, amount, requested_at, status, channel, fine_charged)
  select f.client_id,
         round((f.amount / f.bursts)::numeric, 2),
         (f.day::timestamp at time zone 'UTC') + f.r_time * interval '18 hours' + (i - 1) * interval '20 minutes',
         'approved', 'app', 0
  from fraud_new f
  cross join lateral generate_series(1, f.bursts) i
  returning id, amount, requested_at
)
insert into public.fraud_cases (withdrawal_id, confirmed_at, loss_amount)
select id, requested_at + interval '2 days', amount from inserted;

drop table fraud_new;

-- fines follow from the policy: over the limit in force that day = processed and fined
update public.withdrawal_attempts w
set status = 'approved_over_limit', fine_charged = p.over_limit_fee
from public.policy p
where w.status = 'approved'
  and w.amount > case when (w.requested_at at time zone 'UTC')::date < p.effective_date
                      then p.old_limit else p.new_limit end;

-- ---------- contributions ----------
insert into public.contributions (client_id, amount, contributed_at, type)
select client_id,
       round((case when heavy then (6000 + r_amt * 8800) * (case when post then 1 + contribution_uplift else 1 end)
                   else 400 + r_amt * 1100 end)::numeric, 2),
       (day::timestamp at time zone 'UTC') + interval '6 hours' + r_time * interval '12 hours',
       case when r_type < 0.5 then 'payroll' when r_type < 0.8 then 'deposit' else 'transfer_in' end
from (select g.*, k.contribution_uplift, random() r_hit, random() r_amt, random() r_time, random() r_type
      from grid g cross join knobs k) x
where r_hit < case when heavy then 0.10 else 0.066 end;

-- ---------- tickets and complaints ----------
-- tied to fines (the pain the policy removes)
insert into public.support_tickets (client_id, created_at, category, frustration_score)
select client_id, requested_at + interval '2 hours', 'limit',
       greatest(1, 3 + floor(r_score * 3)::int - case when post and r_calm < frustration_drop then 1 else 0 end)
from (select w.client_id, w.requested_at, k.frustration_drop,
             (w.requested_at at time zone 'UTC')::date >= p.effective_date as post,
             random() r_hit, random() r_score, random() r_calm
      from public.withdrawal_attempts w cross join public.policy p cross join knobs k
      where w.fine_charged > 0) x
where r_hit < 0.15 * case when post then 1 - frustration_drop else 1 end;

insert into public.complaints (client_id, created_at, category, channel, frustration_score, escalated)
select client_id, requested_at + interval '1 day',
       case when r_cat < 0.6 then 'fees' else 'limit' end,
       case when r_ch < 0.4 then 'app' when r_ch < 0.7 then 'phone' else 'branch' end,
       greatest(1, 3 + floor(r_score * 3)::int - case when post and r_calm < frustration_drop then 1 else 0 end),
       r_esc < 0.2
from (select w.client_id, w.requested_at, k.frustration_drop,
             (w.requested_at at time zone 'UTC')::date >= p.effective_date as post,
             random() r_hit, random() r_score, random() r_calm, random() r_cat, random() r_ch, random() r_esc
      from public.withdrawal_attempts w cross join public.policy p cross join knobs k
      where w.fine_charged > 0) x
where r_hit < 0.10 * case when post then 1 - frustration_drop else 1 end;

-- everyday noise, same before and after
insert into public.support_tickets (client_id, created_at, category, frustration_score)
select client_id, (day::timestamp at time zone 'UTC') + interval '10 hours', 'other',
       case when r_score < 0.35 then 1 when r_score < 0.70 then 2 when r_score < 0.93 then 3 else 4 end
from (select g.client_id, g.day, random() r_hit, random() r_score from grid g) x
where r_hit < 0.004;

insert into public.complaints (client_id, created_at, category, channel, frustration_score, escalated)
select client_id, (day::timestamp at time zone 'UTC') + interval '15 hours',
       case when r_cat < 0.7 then 'service' else 'other' end,
       case when r_ch < 0.4 then 'app' when r_ch < 0.7 then 'phone' else 'branch' end,
       2 + floor(r_score * 3)::int,
       r_esc < 0.08
from (select g.client_id, g.day, random() r_hit, random() r_score, random() r_cat,
             random() r_ch, random() r_esc from grid g) x
where r_hit < 0.0012;

-- fraud victims get in touch
insert into public.support_tickets (client_id, created_at, category, frustration_score)
select w.client_id, w.requested_at + interval '1 day', 'fraud', 3 + floor(random() * 3)::int
from public.fraud_cases f
join public.withdrawal_attempts w on w.id = f.withdrawal_id;

-- ---------- closures: frustrated clients sometimes leave, newer ones more often ----------
with upset as (
  select client_id, d.post, max(d.day) as day
  from (
    select client_id, created_at, frustration_score from public.support_tickets
    union all
    select client_id, created_at, frustration_score from public.complaints
  ) e
  cross join public.policy p
  cross join lateral (
    select (e.created_at at time zone 'UTC')::date as day,
           (e.created_at at time zone 'UTC')::date >= p.effective_date as post
  ) d
  where e.frustration_score >= 4
  group by client_id, d.post
),
leaving as materialized (
  -- a closure lands in the same period as the frustration that caused it
  select u.client_id,
         least(u.day + 3 + floor(random() * 8)::int,
               case when u.post then current_date - 1 else current_date - 31 end) as closed_on,
         random() as r,
         case when u.day - c.joined_at < 365 then 0.22
              when u.day - c.joined_at < 1095 then 0.15
              when u.day - c.joined_at < 3650 then 0.09
              else 0.05 end * k.churn_sensitivity as p_close
  from upset u join public.clients c on c.id = u.client_id cross join knobs k
)
update public.clients c
set closed_at = l.closed_on
from (select client_id, min(closed_on) as closed_on
      from leaving where r < p_close
      group by client_id) l
where c.id = l.client_id;

-- nothing happens after an account is closed
delete from public.withdrawal_attempts w using public.clients c
where c.id = w.client_id and (w.requested_at at time zone 'UTC')::date >= c.closed_at;
delete from public.contributions k using public.clients c
where c.id = k.client_id and (k.contributed_at at time zone 'UTC')::date >= c.closed_at;
delete from public.support_tickets s using public.clients c
where c.id = s.client_id and (s.created_at at time zone 'UTC')::date >= c.closed_at;
delete from public.complaints s using public.clients c
where c.id = s.client_id and (s.created_at at time zone 'UTC')::date >= c.closed_at;

-- anything dated in the future hasn't happened yet
delete from public.support_tickets where created_at > now();
delete from public.complaints where created_at > now();
delete from public.fraud_cases where confirmed_at > now();

update public.complaints
set resolved_at = created_at + (1 + floor(random() * 5)) * interval '1 day'
where created_at < now() - interval '6 days';

drop table knobs, profile, grid;

-- ---------- devices and risk scores for history ----------
-- Everyone has a usual device; most confirmed fraud comes from an unknown one.
update public.withdrawal_attempts set device_id = 'dev-' || client_id;

update public.withdrawal_attempts w
set device_id = 'unknown-' || substr(md5(w.client_id || ':' || (w.requested_at at time zone 'UTC')::date), 1, 6)
from public.fraud_cases f
where f.withdrawal_id = w.id
  and abs(hashtext(w.client_id::text || w.requested_at::date::text)) % 10 < 8;

update public.withdrawal_attempts set ip_address = public.ip_for(client_id, device_id);

-- History hours were generated as bank-local time stored in UTC.
update public.withdrawal_attempts w
set signals = public.fraud_signals(w, 'UTC'),
    risk_level = public.risk_of(public.fraud_signals(w, 'UTC'))
where w.status <> 'declined_other';

set app.backfill = 'off';
