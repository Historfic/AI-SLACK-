# Architecture

The system is three n8n workflows reading and writing one Postgres database, with Slack as both the trigger surface for one workflow and the publishing surface for two. This document explains the shape of the system and the non-obvious decisions behind it.

For the day-by-day build order, see [build-plan.md](build-plan.md). For the node-by-node n8n recipe, see [n8n-workflows.md](n8n-workflows.md).

---

## 1. One-page picture

```
                          External sources (mocks → real APIs)
                          ┌───────────┬───────────┬───────────┬─────────────┐
                          │  Shopify  │  Meta Ads │ Google Ads│ Pinterest Ads│
                          └─────┬─────┴─────┬─────┴─────┬─────┴──────┬──────┘
                                │           │           │            │
                                ▼           ▼           ▼            ▼
                          ┌──────────────────────────────────────────────┐
                          │              WF1 — Daily Ingestion           │
                          │   manual / scheduled → read → transform →    │
                          │   upsert into 4 platform tables →            │
                          │   call analytics.refresh_daily_summary(d)    │
                          └──────────────────────────────────────────────┘
                                                │
                                                ▼
                          ┌──────────────────────────────────────────────┐
                          │    analytics schema (Supabase / Postgres)    │
                          │  ┌───────────────┐  ┌──────────────────────┐ │
                          │  │ shopify_daily │  │                      │ │
                          │  │ meta_daily    │  │                      │ │
                          │  │ google_daily  │─▶│   daily_summary      │ │
                          │  │ pinterest_dly │  │   (materialised)     │ │
                          │  └───────────────┘  └──────────┬───────────┘ │
                          │                                ▼             │
                          │             daily_summary_with_comparisons   │
                          │                       (view: yday / d-1 /    │
                          │                              7-day-avg)      │
                          └────────────────┬─────────────────────────────┘
                                           │ service-role read    │ read-only
                                           ▼                      ▼
                          ┌─────────────────────────┐   ┌──────────────────────┐
                          │  WF2 — Daily Report     │   │  WF3 — Slack Agent   │
                          │  17:00 CET / manual     │   │  on @-mention        │
                          │  → format → Slack post  │   │  → Claude tool-use   │
                          │                         │   │    loop → SQL →      │
                          │                         │   │    Claude → reply    │
                          └─────────────┬───────────┘   └───────────┬──────────┘
                                        ▼                           ▼
                                    Slack channel #ai-agent-dev   Slack thread reply
```

---

## 2. The three workflows

### WF1 — Daily Ingestion

**Owns:** moving daily numbers from each external source into `analytics.*` and rolling them up.

**Trigger today:** manual (Day 3). **Trigger eventually:** scheduled, early morning CET, before WF2 fires.

**Shape:** one trigger → four parallel branches (one per platform) — each branch is `read source → transform → upsert into platform table` — then a join → one call to `analytics.refresh_daily_summary(target_date)`.

**Idempotency contract:** running WF1 twice for the same `target_date` produces the same final state. No duplicate rows. `daily_summary` is recomputed from scratch each call, so partial / corrected upstream data is handled correctly on re-run.

**What it does *not* do:** it does not format. It does not post anywhere. It does not read its own previous output. WF1 is the only writer of `shopify_daily`, `meta_daily`, `google_daily`, `pinterest_daily`, and the only caller of `refresh_daily_summary`. Keeping ingestion isolated means the report and the agent can be debugged without touching upstream APIs.

### WF2 — Daily Report

**Owns:** taking a single `daily_summary` row plus its comparisons and posting a formatted Slack message.

**Trigger:** scheduled at 17:00 CET. Also accepts a manual trigger for testing.

**Shape:** trigger → query `analytics.daily_summary_with_comparisons` for the target date → branch on `is_complete` → format (full report or short warning) → Slack `chat.postMessage`.

**Why two formatters not one:** when `is_complete = false` the report would contain misleading partial numbers (e.g., revenue without all ad spend). The warning path posts a short "data incomplete, missing X, Y" message instead, so a human notices and re-runs WF1.

**What it does *not* do:** it does not write to the database. WF2 is purely a reader. If a formatted number looks wrong, the bug is upstream of WF2 — in WF1, in the seed, in `refresh_daily_summary`, or in the comparisons view.

### WF3 — Slack Agent

**Owns:** responding to `@-mentions` with analytical answers backed by SQL against the analytics schema.

**Trigger:** Slack `app_mention` event (Events API webhook or Socket Mode).

**Shape:** event → acknowledge within 3s (thinking emoji reaction so Slack doesn't retry) → Anthropic Messages API call with system prompt and `sql_query` tool definition → tool-use loop (capped at 5 iterations): if response has `tool_use`, execute the SQL via the **read-only** Postgres credential and feed the result back; otherwise the model's text is the final answer → Slack reply in-thread.

**Hard boundary:** WF3 connects to Postgres via the `slack_agent_readonly` role and *only* via that role. This is enforced at the database level (the role has `SELECT` and nothing else). The Day 5 mandatory safety tests verify this end-to-end by trying to `delete`, `drop`, and jailbreak — all must fail.

**Why a tool-use loop, not text-to-SQL in one shot:** the model needs to see real query results to answer questions like "which day was best for margin?" — it issues a query, looks at the rows, possibly issues a refinement, then composes the natural-language answer. A single shot can produce a syntactically valid query that answers the wrong question; the loop lets the model self-correct.

**5-iteration cap:** prevents the model from spinning on an unanswerable question or running away on token cost. If the cap is hit, the bot replies with the last partial answer + a note that it ran out of attempts.

---

## 3. Tables and relationships

All tables live in the `analytics` schema. All time columns are `timestamptz` (tz-aware); all money columns are `numeric(12, 2)`.

```
   ┌──────────────────────┐        ┌──────────────────────┐
   │   shopify_daily      │        │   meta_daily         │
   │   PK metric_date     │        │   PK metric_date     │
   │   revenue, cogs,     │        │   spend, impressions │
   │   orders, sessions   │        │                      │
   └──────────┬───────────┘        └──────────┬───────────┘
              │                               │
              │    ┌──────────────────────┐   │
              │    │   google_daily       │   │
              │    │   PK metric_date     │   │
              │    │   spend, clicks      │   │
              │    └──────────┬───────────┘   │
              │               │               │
              │  ┌──────────────────────┐     │
              │  │   pinterest_daily    │     │
              │  │   PK metric_date     │     │
              │  │   spend, impressions │     │
              │  └──────────┬───────────┘     │
              │             │                 │
              └─────────────┼─────────────────┘
                            │
                            ▼  (read by refresh_daily_summary)
              ┌──────────────────────────────────────────┐
              │   daily_summary                          │
              │   PK metric_date                         │
              │   revenue, cogs, total_ad_spend,         │
              │   meta_spend, google_spend, pin_spend,   │
              │   blended_roas, profit, profit_margin,   │
              │   aov, orders, cvr, sessions,            │
              │   is_complete (true iff all 4 raw rows)  │
              └────────────────────┬─────────────────────┘
                                   │
                                   ▼  (window functions)
              ┌──────────────────────────────────────────┐
              │   daily_summary_with_comparisons (view)  │
              │   <all summary columns>,                 │
              │   <suffix _prev>  — day before           │
              │   <suffix _avg7>  — trailing 7-day avg   │
              │   <suffix _delta_pct> — vs _prev         │
              └──────────────────────────────────────────┘
```

### Why one row per day per platform, no `platform` column

Each raw table is named for exactly one platform. The table name *is* the platform discriminator; adding a `platform` column would be redundant and would weaken the natural primary key (which is just `metric_date`).

The cost of this choice is that adding a new platform later means a new table + a new migration. The benefit is that every query against an existing table is unambiguous about what it's reading, and `metric_date` is a simple PK suitable for upsert.

### Why the four raw tables are not joined directly in WF2 / WF3

We could compute revenue, cogs, total ad spend, ROAS, and the comparisons on every read by joining the four raw tables on `metric_date`. We don't — see the next section for why.

---

## 4. Why `daily_summary` is its own table (not a view)

This is the most consequential design decision in the project and the one most likely to be revisited later. Recording the reasoning here so the decision can be re-evaluated honestly.

**Option A (rejected): make `daily_summary` a view over the four raw tables.**
- Pro: zero duplication; numbers are always derived live.
- Con: every WF2 run and every WF3 query recomputes joins, aggregates, and `numeric` divisions. Cheap at 8 rows; predictably worse at 365.
- Con (decisive): there is no place to put `is_complete`. A view can compute it on the fly, but the workflows need a stable, indexable column — WF2 branches on it, and the LLM in WF3 needs to be able to filter on it cleanly.
- Con: the comparisons view (`_prev`, `_avg7`) needs window functions over a flat daily table. Stacking window functions over a join-and-aggregate view produces query plans that are unpleasant to reason about.

**Option B (chosen): materialised table `daily_summary`, refreshed by an explicit function call.**
- Pro: WF2 and WF3 read a single flat table with one row per day. Window functions for comparisons are trivial.
- Pro: `is_complete` is a real column with real state. A row exists only after `refresh_daily_summary` has been called; the flag captures the "all four platforms reported" condition explicitly.
- Pro: the schema WF3's LLM sees is small and well-named — one table, one row per day, one column per concept. This makes the model's SQL more reliable than it would be against four raw tables joined on a date.
- Con: ingestion order matters. `refresh_daily_summary` must be called *after* all four platform upserts. WF1 enforces this by joining the four branches before the refresh node. If a developer ever calls `refresh_daily_summary` before all four rows exist, `is_complete` will be `false` for that day — recoverable by re-running WF1.

**Option C (rejected): Postgres triggers on each raw table that call `refresh_daily_summary`.**
- Pro: no caller can forget to refresh.
- Con (decisive): during a WF1 run, each of the four upserts would fire the trigger in succession, producing three intermediate `is_complete = false` summary rows before the final correct one. WF2, if it ran concurrently, would see flapping state. Explicit refresh after all four writes is cleaner.

The cost we accept with Option B: one extra n8n node at the end of WF1 and one extra SQL function to maintain. In exchange we get a clean read model and a real completeness flag.

---

## 5. Data flow: how a number reaches Slack

Trace: "yesterday's blended ROAS, displayed in the daily report."

1. WF1 fires (manual today, scheduled later) with `target_date = '2026-05-12'`.
2. Four parallel branches read mock JSON for that date.
3. Each branch transforms the response into one row matching its platform table and `INSERT ... ON CONFLICT (metric_date) DO UPDATE`.
4. After all four upserts succeed, WF1 calls `select analytics.refresh_daily_summary('2026-05-12')`.
5. The function reads the four raw rows, computes `total_ad_spend = meta_spend + google_spend + pinterest_spend` and `blended_roas = revenue / nullif(total_ad_spend, 0)`, upserts a `daily_summary` row with `is_complete = true` (since all four raw rows are present).
6. At 17:00 CET, WF2 fires.
7. WF2 queries `daily_summary_with_comparisons where metric_date = '2026-05-12'`, getting one row with current values, `_prev` values, `_avg7` values, and `_delta_pct` columns precomputed by the view.
8. WF2's IF node branches on `is_complete` — `true` here, so the full-report formatter runs.
9. The JS formatter applies the format spec (CLAUDE.md §3): `Intl.NumberFormat('en-IE', { style: 'currency', currency: 'EUR' })` on currency fields, `+/-` prefix on percentages, ROAS to 1dp, CVR ×100 for display.
10. The formatted string is posted to `#ai-agent-dev` via Slack's `chat.postMessage`.

WF3 follows the same read path (step 7 onward) but enters via an `@-mention`, runs a Claude tool-use loop with the read-only credential, and posts the result as a thread reply.

---

## 6. Time boundaries

All daily aggregates are bucketed by **CET calendar day**. `metric_date` is a `date`, not a `timestamptz` — the timezone is implicit in the convention, not stored per-row.

- The 17:00 CET WF2 schedule reads "yesterday's CET day" — the day boundary at midnight CET is the cutoff.
- Mock data and seed data use `metric_date` values like `'2026-05-12'` with no timezone suffix; they mean "the CET day starting 2026-05-12 00:00 CET."
- When real APIs are wired in later, the daily totals each platform returns must be re-bucketed if their native day boundary is not CET. Shopify lets you set the store timezone (set to CET); Meta and Google honour a timezone parameter; Pinterest uses the ad account's timezone setting.

Getting this wrong silently produces "off by one day" reports that are nearly impossible to debug from the Slack output alone. Pin it down before wiring real credentials.

---

## 7. What this architecture does not handle

Honest list of known limitations:

- **Intra-day refresh.** The system computes one summary row per day, taken at WF2 fire time. We do not support "what's revenue right now at 14:00?" That would require either a different table or a streaming pipeline.
- **Multi-store / multi-account.** Each raw table has one row per `metric_date`. Adding a second Shopify store would require either a `store_id` column (breaking the simple PK) or per-store tables. Out of scope for the 5-day sprint.
- **Currency conversion.** Everything is EUR. Mixed-currency stores would require a conversion step in each WF1 transform.
- **Historical backfill UX.** WF1 can be re-run for any `target_date`, but there is no batch backfill workflow. To reload a month, you'd loop manually.
- **Error alerting.** Phase 5 / scope-drop #1 in the build plan. Not built in the 5-day sprint.

Each of these is a deliberate omission, not an oversight. Adding them is straightforward when the requirement appears.
