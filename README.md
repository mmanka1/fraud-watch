# Fraud Watch

Checks every withdrawal as it is requested and holds suspicious money before it
leaves, so one bad withdrawal does not turn into a string of them. Built on
Supabase for a hackathon. **All data is made up.**

The scenario: a bank raises its withdrawal limit from $5,000 to $10,000, so each
fraudulent withdrawal can now take more.

## How it works

A Postgres trigger scores each new withdrawal against five warning signs before
the row is saved:

| Sign | Default |
|---|---|
| New device | Not used by this client more than 24 hours ago |
| Rapid repeat | Another withdrawal in the previous 30 minutes |
| Unusual amount | More than 3x the client's 30-day average |
| Near limit | At least 80% of the withdrawal limit |
| Odd hour | Between midnight and 5am (Toronto time) |

No signs: paid. One: paid, with an alert. Two or more: **held** until an analyst
releases or blocks it. Supabase Realtime pushes each change to the screen.

## Pages

- **Fraud watch** (`fraud.html`): live feed and holds. "Simulate attack" shows
  the first withdrawal raising an alert and the next two being held.
- **Alert map** (`alerts3d.html`): alerts in 3D by tenure, country and amount,
  with search and filters, and a before/after view of the limit change.
- **Rules** (`rules.html`): turn signs on or off, tune them and set when money is
  held, with a preview of the effect on past withdrawals.

## Run it

You need Docker (running), Node.js and Python 3. Run these from the project
folder.

1. Start Supabase. The first run downloads its images (several GB), then creates
   the tables and loads the demo data.

   ```bash
   npx supabase@latest start -x edge-runtime,logflare,vector,imgproxy,storage-api,mailpit
   ```

2. Create your local config.

   ```bash
   cp dashboard/config.example.js dashboard/config.js
   ```

3. Print your local key, then paste the `ANON_KEY` value into
   `dashboard/config.js`.

   ```bash
   npx supabase@latest status -o env
   ```

4. Serve the pages and open <http://localhost:5173>.

   ```bash
   python3 -m http.server 5173 --bind 127.0.0.1 --directory dashboard
   ```

The pages load supabase-js and Plotly from a CDN, so they need an internet
connection.

To rebuild the data and restore the default rules:

```bash
npx supabase@latest db reset
```

## Deploy

**Database (hosted Supabase):** apply the migrations and demo data once.

```bash
npx supabase@latest login
npx supabase@latest link --project-ref <your-project-ref>
npx supabase@latest db push --remote --include-seed
```

**Pages (Vercel):** import this repository and add two environment variables,
`SUPABASE_URL` and `SUPABASE_ANON_KEY` (the anon or publishable key, never a
secret key). `vercel.json` handles the rest.

A deployed copy is open to anyone who has the address. See Limits below.

## Layout

| Path | Contents |
|---|---|
| `supabase/migrations/` | Tables, views, scoring trigger, rules |
| `supabase/seed.sql` | 2,000 made-up clients and 60 days of activity; scenario settings at the top |
| `dashboard/` | Plain HTML pages, no build step |
| `docs/` | Design notes |

The database also has views measuring the limit change's effect on liquidity,
fines, complaints and retention (`impact_summary`, `net_impact`). No page shows
them at the moment.

## Limits

This is a local demo, not production code.

- No logins: anyone with the page can release or block withdrawals, change the
  rules, and read client names and IP addresses.
- The made-up fraud was seeded with these warning signs, so its catch rate says
  nothing about real-world accuracy.
