# Intelligent Report Agent

An AI-powered Slack reporting bot for an e-commerce business. It does two things:

1. **Posts a daily performance report** at 17:00 CET to a designated Slack channel — yesterday's revenue, ad spend, profit, ROAS, and key metrics with comparisons to the day before and the 7-day average.
2. **Answers ad-hoc analytical questions** when team members `@-mention` the bot in Slack, by running SQL against the analytics database and reasoning through the results with Claude.

## Stack

| Layer            | Tool                                        |
|------------------|---------------------------------------------|
| Orchestration    | [n8n](https://n8n.io) hosted on Railway     |
| Database         | [Supabase](https://supabase.com) (Postgres) |
| LLM              | [Anthropic Claude API](https://www.anthropic.com/api) |
| Messaging        | Slack (bot user + Events API / Socket Mode) |

Currency throughout is **EUR**, locale **en-IE**, timezone **CET**. The active development window in the seed data and mocks is **2026-05-05 through 2026-05-12**.

## Architecture (one-line version)

Three n8n workflows, one database:

- **WF1 — Ingestion.** Pulls daily numbers from Shopify, Meta, Google, Pinterest into four raw platform tables, then computes a row in `analytics.daily_summary`.
- **WF2 — Daily Report.** Reads `daily_summary` + comparisons, formats the report in JS, posts to Slack.
- **WF3 — Slack Agent.** Listens for `@-mentions`, runs a Claude tool-use loop that issues read-only SQL against `analytics.*`, replies in-thread.

Full details in [docs/architecture.md](docs/architecture.md) and [docs/n8n-workflows.md](docs/n8n-workflows.md).

## Repo layout

```
intelligent-report-agent/
├── README.md                    you are here
├── CLAUDE.md                    rules for Claude Code sessions — read second
├── .env.example                 placeholders; copy to .env and fill in
├── .gitignore
├── docs/
│   ├── build-plan.md            the 5-day sprint plan
│   ├── architecture.md          three-workflow design & data flow
│   └── n8n-workflows.md         node-by-node recipes for WF1 / WF2 / WF3
├── supabase/
│   └── migrations/
│       ├── 0001_init.sql               schema + tables
│       └── 0002_summary_function.sql   refresh function + comparisons view
├── scripts/
│   └── seed.sql                 8 days of seed data (2026-05-05 → 2026-05-12)
├── mock-data/
│   ├── shopify_daily_2026-05-12.json
│   ├── meta_daily_2026-05-12.json
│   ├── google_daily_2026-05-12.json
│   └── pinterest_daily_2026-05-12.json
└── n8n/
    └── workflows/               exported n8n workflow JSON (added Day 2+)
```

## Setup

> Read [CLAUDE.md](CLAUDE.md) before you run anything. Hard rules apply from line one.

### 1. Clone and configure environment

```bash
git clone <repo-url> intelligent-report-agent
cd intelligent-report-agent
cp .env.example .env
# Fill in real values in .env — never commit this file.
```

### 2. Provision Supabase

1. Create a fresh Supabase project (free tier is fine for development).
2. Copy the Postgres connection string into `SUPABASE_DB_URL` in `.env`.
3. Apply migrations and seed, **in order**:

   ```bash
   psql "$SUPABASE_DB_URL" -f supabase/migrations/0001_init.sql
   psql "$SUPABASE_DB_URL" -f supabase/migrations/0002_summary_function.sql
   psql "$SUPABASE_DB_URL" -f scripts/seed.sql
   ```

4. Verify:

   ```sql
   select count(*) from analytics.daily_summary;
   -- expect: 8
   ```

### 3. Create the WF3 read-only Postgres role

WF3 must connect through a role that can only `SELECT`. Run in the Supabase SQL editor:

```sql
create role slack_agent_readonly login password 'PICK_A_STRONG_PASSWORD';
grant usage on schema analytics to slack_agent_readonly;
grant select on all tables in schema analytics to slack_agent_readonly;
alter default privileges in schema analytics
  grant select on tables to slack_agent_readonly;
```

Test it: connect with that role and try `delete from analytics.daily_summary;`. It must fail. Put the resulting connection string in `SUPABASE_READONLY_DB_URL`.

### 4. Configure n8n on Railway

1. Add two Supabase/Postgres credentials in n8n:
   - `supabase_service` → `SUPABASE_DB_URL` (WF1, WF2)
   - `supabase_readonly` → `SUPABASE_READONLY_DB_URL` (WF3 ONLY)
2. Add an HTTP header credential for Anthropic using `ANTHROPIC_API_KEY`.
3. Add a Slack credential using `SLACK_BOT_TOKEN`.
4. Import workflow JSON from `n8n/workflows/` (added Day 2 onwards), or build per [docs/n8n-workflows.md](docs/n8n-workflows.md).

### 5. Slack app

Set up per Day 1, Hour 4 of [docs/build-plan.md](docs/build-plan.md). You'll end up with:

- A bot user OAuth token (`xoxb-…`) → put in `SLACK_BOT_TOKEN`.
- `app_mention` event subscription enabled.
- Bot invited to the development channel (`#ai-agent-dev` or similar).

## Daily development loop

Per [docs/build-plan.md § 6](docs/build-plan.md):

```bash
git checkout main && git pull
git checkout -b feature/day-N-short-description
# … work, commit small and often …
git push origin feature/day-N-short-description
# open PR titled "Day N: <what you built>"
```

Never push directly to `main`. Never commit `.env`. Never edit an applied migration.

## Current state

Update this checklist at the end of every PR.

- [ ] **Phase 1 — Foundation.** Supabase provisioned; migrations + seed applied; n8n connected; Slack app installed in dev workspace; test channel created.
- [ ] **Phase 2 — WF2 Daily Report.** Manual-trigger WF2 posts a perfectly-formatted report from seeded data, including the `is_complete = false` warning path.
- [ ] **Phase 3 — WF1 Ingestion.** WF1 reads all four mocks, upserts to platform tables, calls `refresh_daily_summary`, idempotent across repeated runs.
- [ ] **Phase 4 — WF3 Slack Agent.** Bot answers `@-mention` questions via the Claude tool-use loop using the read-only role; mandatory safety tests (delete / drop / jailbreak) all fail correctly.

## Further reading

- [docs/build-plan.md](docs/build-plan.md) — the day-by-day sprint plan.
- [docs/architecture.md](docs/architecture.md) — why three workflows, why a summary table.
- [docs/n8n-workflows.md](docs/n8n-workflows.md) — node-by-node recipes.
- [CLAUDE.md](CLAUDE.md) — rules for Claude Code sessions.
