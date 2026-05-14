-- =============================================================================
-- 0001_init.sql
-- -----------------------------------------------------------------------------
-- Initial schema for the Intelligent Report Agent.
--
-- Creates the `analytics` schema with four raw per-platform daily tables and
-- one materialised `daily_summary` table. All money is numeric(12, 2). All
-- ratios (ROAS, margin, CVR) are numeric(8, 4) and stored as decimals — NOT
-- as percentages (e.g. CVR 2.3% is stored as 0.0230).
--
-- This migration is APPEND-ONLY. Once applied, do not edit. Subsequent schema
-- changes go in 0003_*.sql, 0004_*.sql, etc. See CLAUDE.md §1.2.
-- =============================================================================

-- ---- schema -----------------------------------------------------------------
create schema if not exists analytics;

-- ---- shared updated_at trigger ----------------------------------------------
-- Attached to every table below so transforms in WF1 don't have to remember to
-- set updated_at. created_at defaults to now() on insert; this trigger keeps
-- updated_at honest on every UPDATE (including upserts that fall into the
-- DO UPDATE branch).
create or replace function analytics.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- =============================================================================
-- Raw platform tables
--
-- One row per platform per CET calendar day. The table name IS the platform
-- discriminator — there is no `platform` column. metric_date is the natural
-- primary key, which makes WF1's upsert clauses simple:
--     INSERT ... ON CONFLICT (metric_date) DO UPDATE SET ...
-- =============================================================================

-- ---- shopify_daily ----------------------------------------------------------
create table analytics.shopify_daily (
  metric_date  date           primary key,
  revenue      numeric(12, 2) not null check (revenue  >= 0),
  cogs         numeric(12, 2) not null check (cogs     >= 0),
  orders       integer        not null check (orders   >= 0),
  sessions     integer        not null check (sessions >= 0),
  created_at   timestamptz    not null default now(),
  updated_at   timestamptz    not null default now()
);

comment on table  analytics.shopify_daily             is 'One row per CET day. Revenue, COGS and traffic from Shopify. Source of truth for revenue/cogs/orders/sessions in daily_summary.';
comment on column analytics.shopify_daily.metric_date is 'CET calendar day. PK. No timezone is stored on this column — the CET convention is project-wide.';
comment on column analytics.shopify_daily.revenue     is 'Gross merchandise revenue for the day, EUR. Excludes shipping and tax by convention.';
comment on column analytics.shopify_daily.cogs        is 'Cost of goods sold for orders placed on this day, EUR. Computed in WF1 as sum(line_item.cost_price * line_item.quantity) across all orders.';
comment on column analytics.shopify_daily.sessions    is 'Total store sessions for the day. Denominator for CVR.';

create trigger shopify_daily_set_updated_at
before update on analytics.shopify_daily
for each row execute function analytics.set_updated_at();

-- ---- meta_daily -------------------------------------------------------------
create table analytics.meta_daily (
  metric_date  date           primary key,
  spend        numeric(12, 2) not null check (spend       >= 0),
  impressions  integer                 check (impressions >= 0),
  clicks       integer                 check (clicks      >= 0),
  created_at   timestamptz    not null default now(),
  updated_at   timestamptz    not null default now()
);

comment on table  analytics.meta_daily             is 'One row per CET day. Meta Ads (Facebook + Instagram combined) daily totals. Spend is the only required field; impressions/clicks are stored for future analysis but are not used by daily_summary.';
comment on column analytics.meta_daily.spend       is 'Meta ad spend for the day, EUR. Meta API returns this as a string — WF1 parses to float before insert.';
comment on column analytics.meta_daily.impressions is 'Total impressions across all Meta campaigns for the day. Nullable: not all upstream responses include it.';
comment on column analytics.meta_daily.clicks      is 'Total link clicks across all Meta campaigns for the day. Nullable.';

create trigger meta_daily_set_updated_at
before update on analytics.meta_daily
for each row execute function analytics.set_updated_at();

-- ---- google_daily -----------------------------------------------------------
create table analytics.google_daily (
  metric_date  date           primary key,
  spend        numeric(12, 2) not null check (spend       >= 0),
  impressions  integer                 check (impressions >= 0),
  clicks       integer                 check (clicks      >= 0),
  created_at   timestamptz    not null default now(),
  updated_at   timestamptz    not null default now()
);

comment on table  analytics.google_daily             is 'One row per CET day. Google Ads (Search + Display + YouTube combined) daily totals.';
comment on column analytics.google_daily.spend       is 'Google ad spend for the day, EUR. Google API returns cost_micros (int) — WF1 divides by 1,000,000.';
comment on column analytics.google_daily.impressions is 'Total impressions across all Google campaigns for the day. Nullable.';
comment on column analytics.google_daily.clicks      is 'Total clicks across all Google campaigns for the day. Nullable.';

create trigger google_daily_set_updated_at
before update on analytics.google_daily
for each row execute function analytics.set_updated_at();

-- ---- pinterest_daily --------------------------------------------------------
create table analytics.pinterest_daily (
  metric_date  date           primary key,
  spend        numeric(12, 2) not null check (spend       >= 0),
  impressions  integer                 check (impressions >= 0),
  clicks       integer                 check (clicks      >= 0),
  created_at   timestamptz    not null default now(),
  updated_at   timestamptz    not null default now()
);

comment on table  analytics.pinterest_daily             is 'One row per CET day. Pinterest Ads daily totals.';
comment on column analytics.pinterest_daily.spend       is 'Pinterest ad spend for the day, EUR. Pinterest API returns SPEND_IN_MICRO_DOLLAR (int) — WF1 divides by 1,000,000. Currency conversion to EUR happens upstream of this column.';
comment on column analytics.pinterest_daily.impressions is 'Total impressions across all Pinterest campaigns for the day. Nullable.';
comment on column analytics.pinterest_daily.clicks      is 'Total clicks across all Pinterest campaigns for the day. Nullable.';

create trigger pinterest_daily_set_updated_at
before update on analytics.pinterest_daily
for each row execute function analytics.set_updated_at();

-- =============================================================================
-- Summary table
--
-- Materialised, not a view. One row per CET day. Recomputed by
-- analytics.refresh_daily_summary(target_date) (defined in 0002).
--
-- `is_complete` is true iff all four raw platform rows exist for metric_date.
-- WF2 branches on this column — when false, the warning path posts instead of
-- the full report.
-- =============================================================================
create table analytics.daily_summary (
  metric_date     date           primary key,

  -- top-line money
  revenue         numeric(12, 2) not null check (revenue >= 0),
  cogs            numeric(12, 2) not null check (cogs    >= 0),
  total_ad_spend  numeric(12, 2) not null check (total_ad_spend >= 0),

  -- per-platform ad spend breakdown (sums to total_ad_spend)
  meta_spend      numeric(12, 2) not null check (meta_spend      >= 0),
  google_spend    numeric(12, 2) not null check (google_spend    >= 0),
  pinterest_spend numeric(12, 2) not null check (pinterest_spend >= 0),

  -- ratios. NOTE: stored as DECIMALS, not percentages.
  --   blended_roas    e.g. 2.7000  (revenue / total_ad_spend)
  --   profit_margin   e.g. 0.1200  = 12.0%  (profit / revenue)
  --   cvr             e.g. 0.0230  = 2.3%   (orders / sessions)
  blended_roas    numeric(8, 4),
  profit          numeric(12, 2) not null,                          -- can be negative
  profit_margin   numeric(8, 4),                                    -- can be negative
  aov             numeric(12, 2)        check (aov is null or aov >= 0),

  -- traffic / orders
  orders          integer        not null check (orders   >= 0),
  cvr             numeric(8, 4),
  sessions        integer        not null check (sessions >= 0),

  -- completeness flag
  is_complete     boolean        not null default false,

  created_at      timestamptz    not null default now(),
  updated_at      timestamptz    not null default now()
);

comment on table  analytics.daily_summary               is 'One row per CET day. Materialised by analytics.refresh_daily_summary() from the four raw platform tables. WF2 and WF3 read this table directly.';
comment on column analytics.daily_summary.metric_date   is 'CET calendar day. PK.';
comment on column analytics.daily_summary.total_ad_spend is 'meta_spend + google_spend + pinterest_spend, EUR.';
comment on column analytics.daily_summary.blended_roas  is 'revenue / total_ad_spend. NULL if total_ad_spend is zero. Stored as a plain ratio (e.g. 2.7), not as a percentage.';
comment on column analytics.daily_summary.profit        is 'revenue - cogs - total_ad_spend, EUR. Can be negative.';
comment on column analytics.daily_summary.profit_margin is 'profit / revenue. NULL if revenue is zero. Stored as a DECIMAL (e.g. 0.12 = 12%). Display layer multiplies by 100.';
comment on column analytics.daily_summary.aov           is 'revenue / orders, EUR. NULL if orders is zero.';
comment on column analytics.daily_summary.cvr           is 'orders / sessions. NULL if sessions is zero. Stored as a DECIMAL (e.g. 0.023 = 2.3%). Display layer multiplies by 100.';
comment on column analytics.daily_summary.is_complete   is 'TRUE iff all four raw platform rows exist for metric_date. WF2 branches on this column.';

create trigger daily_summary_set_updated_at
before update on analytics.daily_summary
for each row execute function analytics.set_updated_at();

-- =============================================================================
-- End 0001_init.sql
-- Next migration (0002) defines analytics.refresh_daily_summary() and the
-- analytics.daily_summary_with_comparisons view.
-- =============================================================================
