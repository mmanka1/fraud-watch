-- Live fraud holds: score each withdrawal before it is saved.
-- Design: docs/superpowers/specs/2026-12-10-live-fraud-holds-design.md

alter table public.withdrawal_attempts
  add column device_id   text,
  add column risk_level  text check (risk_level in ('low', 'medium', 'high')),
  add column signals     text[] not null default '{}',
  add column is_live     boolean not null default false,  -- made by the demo buttons
  add column reviewed_at timestamptz;

alter table public.withdrawal_attempts drop constraint withdrawal_attempts_status_check;
alter table public.withdrawal_attempts add constraint withdrawal_attempts_status_check
  check (status in ('approved', 'approved_over_limit', 'declined_other', 'held', 'blocked'));

-- Warning signs for one withdrawal, judged only on what happened before it.
-- bank_tz: the zone "odd hour" is judged in.
create function public.fraud_signals(w public.withdrawal_attempts, bank_tz text)
returns text[]
language sql stable set search_path = public as $$
  with p as (select * from public.policy),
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
    case when w.device_id is not null
          and exists (select 1 from earlier
                      where device_id is not null and requested_at < w.requested_at - interval '24 hours')
          and not exists (select 1 from earlier
                          where device_id = w.device_id and requested_at < w.requested_at - interval '24 hours')
         then 'new_device' end,
    case when exists (select 1 from earlier where requested_at >= w.requested_at - interval '30 minutes')
         then 'velocity' end,
    case when usual.n >= 3 and w.amount > 3 * usual.avg_amount then 'unusual_amount' end,
    case when w.amount >= 0.8 * case when (w.requested_at at time zone 'UTC')::date < p.effective_date
                                     then p.old_limit else p.new_limit end
         then 'near_limit' end,
    case when extract(hour from w.requested_at at time zone bank_tz) < 5 then 'odd_hour' end
  ], null)
  from p, usual
$$;

create function public.risk_of(signals text[]) returns text
language sql immutable as $$
  select case cardinality(signals) when 0 then 'low' when 1 then 'medium' else 'high' end
$$;

create function public.score_withdrawal() returns trigger
language plpgsql set search_path = public as $$
declare p public.policy;
begin
  -- the seed loads history with this switched on; history is never held
  if current_setting('app.backfill', true) = 'on' or new.status = 'declined_other' then
    return new;
  end if;

  new.signals := public.fraud_signals(new, 'America/Toronto');
  new.risk_level := public.risk_of(new.signals);

  select * into p from public.policy;
  if new.risk_level = 'high' then
    new.status := 'held';
    new.fine_charged := 0;
  elsif new.amount > p.new_limit then
    new.status := 'approved_over_limit';
    new.fine_charged := p.over_limit_fee;
  else
    new.status := 'approved';
    new.fine_charged := 0;
  end if;
  return new;
end $$;

create trigger score_withdrawal
before insert on public.withdrawal_attempts
for each row execute function public.score_withdrawal();

-- Analyst decision on a held withdrawal. Demo only: anyone with the page can call it.
create function public.review_withdrawal(p_id bigint, p_decision text)
returns public.withdrawal_attempts
language plpgsql security definer set search_path = public as $$
declare result public.withdrawal_attempts;
begin
  if p_decision not in ('release', 'block') then
    raise exception 'decision must be release or block';
  end if;

  update public.withdrawal_attempts w
  set status = case when p_decision = 'block' then 'blocked'
                    when w.amount > p.new_limit then 'approved_over_limit'
                    else 'approved' end,
      fine_charged = case when p_decision = 'release' and w.amount > p.new_limit
                          then p.over_limit_fee else 0 end,
      reviewed_at = now()
  from public.policy p
  where w.id = p_id and w.status = 'held'
  returning w.* into result;

  if result.id is null then
    raise exception 'withdrawal % is not on hold', p_id;
  end if;
  return result;
end $$;

-- Demo traffic. Normal: a client's usual device and amount.
-- Attack: an unknown device, called once per step with rising amounts.
create function public.simulate_withdrawal(
  p_attack boolean default false, p_client bigint default null,
  p_device text default null, p_step int default 1)
returns public.withdrawal_attempts
language plpgsql security definer set search_path = public as $$
declare
  v_client bigint := p_client;
  v_avg numeric;
  v_limit numeric;
  v_amount numeric;
  result public.withdrawal_attempts;
begin
  select new_limit into v_limit from public.policy;

  if v_client is null then
    select c.id into v_client
    from public.clients c
    where c.closed_at is null
      and (select count(*) from public.withdrawal_attempts w
           where w.client_id = c.id and not w.is_live and w.requested_at > now() - interval '30 days') >= 5
      and not exists (select 1 from public.withdrawal_attempts w where w.client_id = c.id and w.is_live)
    order by random()
    limit 1;
  end if;

  select avg(amount) into v_avg
  from public.withdrawal_attempts
  where client_id = v_client and not is_live and status in ('approved', 'approved_over_limit')
    and requested_at > now() - interval '30 days';

  if v_client is null or v_avg is null then
    raise exception 'no client with enough history; reset the live demo or reseed';
  end if;

  v_amount := case
    when not p_attack then least(v_avg * (0.7 + random() * 0.4), v_limit * 0.7)
    when p_step = 1 then least(v_avg * 1.1, v_limit * 0.7)
    when p_step = 2 then least(v_avg * 2.5, v_limit * 0.75)
    else v_limit * 0.95
  end;

  insert into public.withdrawal_attempts (client_id, amount, requested_at, status, channel, device_id, is_live)
  values (v_client, round(v_amount, 2), clock_timestamp(), 'approved', 'app',
          case when p_attack then coalesce(p_device, 'unknown-' || substr(md5(random()::text), 1, 6))
               else 'dev-' || v_client end,
          true)
  returning * into result;
  return result;
end $$;

create function public.reset_live_demo() returns void
language sql security definer set search_path = public as $$
  delete from public.withdrawal_attempts where is_live
$$;

revoke execute on function public.review_withdrawal(bigint, text),
  public.simulate_withdrawal(boolean, bigint, text, int), public.reset_live_demo() from public;
grant execute on function public.review_withdrawal(bigint, text),
  public.simulate_withdrawal(boolean, bigint, text, int), public.reset_live_demo() to anon, authenticated;

-- How the rules would have done on past withdrawals.
create view public.fraud_scorecard with (security_invoker = true) as
select count(*) filter (where f.id is not null) as fraud_withdrawals,
       count(*) filter (where f.id is not null and w.risk_level = 'high') as fraud_held,
       count(*) filter (where f.id is not null and w.risk_level = 'medium') as fraud_alerted,
       count(*) filter (where f.id is not null and w.risk_level = 'low') as fraud_missed,
       coalesce(sum(f.loss_amount), 0) as fraud_amount,
       coalesce(sum(f.loss_amount) filter (where w.risk_level = 'high'), 0) as fraud_amount_held,
       count(*) filter (where f.id is null) as honest_withdrawals,
       count(*) filter (where f.id is null and w.risk_level = 'high') as honest_held,
       count(*) filter (where f.id is null and w.risk_level = 'medium') as honest_alerted
from public.withdrawal_attempts w
left join public.fraud_cases f on f.withdrawal_id = w.id
where not w.is_live and w.status <> 'declined_other';

grant select on public.fraud_scorecard to anon, authenticated;

-- push inserts and updates to the live page
alter publication supabase_realtime add table public.withdrawal_attempts;
