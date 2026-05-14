-- =============================================================================
-- 0002_summary_function.sql
-- -----------------------------------------------------------------------------
-- Defines:
--   (a) analytics.refresh_daily_summary(target_date date)
--          Recomputes the daily_summary row for target_date from the four
--          raw platform tables. Called by WF1 once per ingestion run, after
--          all four platform upserts have completed.
--
--   (b) analytics.daily_summary_with_comparisons (view)
--          For each daily_summary row, exposes the same row plus prev-day
--          (_prev) values, 7-day trailing average (_avg7) values, and
--          computed delta percentages (_delta_pct). Read by WF2 and WF3.
--
-- This migration is APPEND-ONLY (see CLAUDE.md §1.2). Schema changes go in
-- 0003_*.sql, 0004_*.sql, etc.
-- =============================================================================


-- =============================================================================
-- (a) refresh_daily_summary
-- =============================================================================
create or replace function analytics.refresh_daily_summary(target_date date)
returns void
language plpgsql
as $$
declare
  -- raw values (NULL when the corresponding platform row is missing)
  r_revenue          numeric(12, 2);
  r_cogs             numeric(12, 2);
  r_orders           integer;
  r_sessions         integer;
  r_meta_spend       numeric(12, 2);
  r_google_spend     numeric(12, 2);
  r_pinterest_spend  numeric(12, 2);

  -- presence flags
  has_shopify        boolean := false;
  has_meta           boolean := false;
  has_google         boolean := false;
  has_pinterest      boolean := false;

  -- computed values
  c_total_ad_spend   numeric(12, 2);
  c_profit           numeric(12, 2);
  c_blended_roas     numeric(8, 4);
  c_profit_margin    numeric(8, 4);
  c_aov              numeric(12, 2);
  c_cvr              numeric(8, 4);
  c_is_complete      boolean;
begin
  -- ---- pull from each raw table; FOUND flips to true iff a row was returned
  select s.revenue, s.cogs, s.orders, s.sessions
    into r_revenue, r_cogs, r_orders, r_sessions
    from analytics.shopify_daily s
   where s.metric_date = target_date;
  has_shopify := found;

  select m.spend into r_meta_spend
    from analytics.meta_daily m
   where m.metric_date = target_date;
  has_meta := found;

  select g.spend into r_google_spend
    from analytics.google_daily g
   where g.metric_date = target_date;
  has_google := found;

  select p.spend into r_pinterest_spend
    from analytics.pinterest_daily p
   where p.metric_date = target_date;
  has_pinterest := found;

  -- ---- coalesce missing values to 0 so we can still produce a row.
  -- The is_complete flag below makes it explicit when this happened.
  r_revenue         := coalesce(r_revenue,         0);
  r_cogs            := coalesce(r_cogs,            0);
  r_orders          := coalesce(r_orders,          0);
  r_sessions        := coalesce(r_sessions,        0);
  r_meta_spend      := coalesce(r_meta_spend,      0);
  r_google_spend    := coalesce(r_google_spend,    0);
  r_pinterest_spend := coalesce(r_pinterest_spend, 0);

  -- ---- derived fields ------------------------------------------------------
  c_total_ad_spend := r_meta_spend + r_google_spend + r_pinterest_spend;
  c_profit         := r_revenue - r_cogs - c_total_ad_spend;

  -- Ratios: NULL when denominator is zero (the honest "undefined" answer).
  -- Stored as DECIMALS (e.g. 0.12 = 12%), not percentages. See CLAUDE.md §3.
  c_blended_roas   := case when c_total_ad_spend > 0 then r_revenue / c_total_ad_spend                end;
  c_profit_margin  := case when r_revenue        > 0 then c_profit  / r_revenue                       end;
  c_aov            := case when r_orders         > 0 then r_revenue / r_orders                        end;
  c_cvr            := case when r_sessions       > 0 then r_orders::numeric / r_sessions              end;

  c_is_complete := has_shopify and has_meta and has_google and has_pinterest;

  -- ---- upsert into daily_summary ------------------------------------------
  insert into analytics.daily_summary (
    metric_date,
    revenue, cogs, total_ad_spend,
    meta_spend, google_spend, pinterest_spend,
    blended_roas, profit, profit_margin, aov,
    orders, cvr, sessions,
    is_complete
  ) values (
    target_date,
    r_revenue, r_cogs, c_total_ad_spend,
    r_meta_spend, r_google_spend, r_pinterest_spend,
    c_blended_roas, c_profit, c_profit_margin, c_aov,
    r_orders, c_cvr, r_sessions,
    c_is_complete
  )
  on conflict (metric_date) do update set
    revenue         = excluded.revenue,
    cogs            = excluded.cogs,
    total_ad_spend  = excluded.total_ad_spend,
    meta_spend      = excluded.meta_spend,
    google_spend    = excluded.google_spend,
    pinterest_spend = excluded.pinterest_spend,
    blended_roas    = excluded.blended_roas,
    profit          = excluded.profit,
    profit_margin   = excluded.profit_margin,
    aov             = excluded.aov,
    orders          = excluded.orders,
    cvr             = excluded.cvr,
    sessions        = excluded.sessions,
    is_complete     = excluded.is_complete;
end;
$$;

comment on function analytics.refresh_daily_summary(date) is
  'Recompute analytics.daily_summary for target_date from the four raw platform tables. Missing platform rows are treated as zeros, and is_complete is set to true only when all four platform rows exist. Idempotent: safe to call repeatedly for the same date.';


-- =============================================================================
-- (b) daily_summary_with_comparisons
-- -----------------------------------------------------------------------------
-- For each row in daily_summary, exposes:
--   <col>             current-day value (from daily_summary)
--   <col>_prev        value from the previous calendar day (LAG by date order)
--   <col>_avg7        trailing 7-day average ENDING THE DAY BEFORE
--                     (window frame: rows 7 preceding to 1 preceding)
--   <col>_delta_pct   (current - prev) / prev, as a decimal (0.12 = +12%).
--                     NULL when prev is NULL or zero.
--
-- NOTE on completeness: _prev and _avg7 do NOT filter to is_complete = true.
-- If yesterday's row was partial, today's _prev will reflect that partial data.
-- WF2's warning path prevents reports on incomplete days, so in practice by
-- the time a day appears as someone's _prev it should already be backfilled.
-- =============================================================================
create or replace view analytics.daily_summary_with_comparisons as
with windowed as (
  select
    d.*,

    -- ---- previous-day values --------------------------------------------
    lag(d.revenue)         over wprev as revenue_prev,
    lag(d.cogs)            over wprev as cogs_prev,
    lag(d.total_ad_spend)  over wprev as total_ad_spend_prev,
    lag(d.meta_spend)      over wprev as meta_spend_prev,
    lag(d.google_spend)    over wprev as google_spend_prev,
    lag(d.pinterest_spend) over wprev as pinterest_spend_prev,
    lag(d.blended_roas)    over wprev as blended_roas_prev,
    lag(d.profit)          over wprev as profit_prev,
    lag(d.profit_margin)   over wprev as profit_margin_prev,
    lag(d.aov)             over wprev as aov_prev,
    lag(d.orders)          over wprev as orders_prev,
    lag(d.cvr)             over wprev as cvr_prev,
    lag(d.sessions)        over wprev as sessions_prev,

    -- ---- 7-day trailing average (excludes current row) ------------------
    avg(d.revenue)         over w7 as revenue_avg7,
    avg(d.cogs)            over w7 as cogs_avg7,
    avg(d.total_ad_spend)  over w7 as total_ad_spend_avg7,
    avg(d.meta_spend)      over w7 as meta_spend_avg7,
    avg(d.google_spend)    over w7 as google_spend_avg7,
    avg(d.pinterest_spend) over w7 as pinterest_spend_avg7,
    avg(d.blended_roas)    over w7 as blended_roas_avg7,
    avg(d.profit)          over w7 as profit_avg7,
    avg(d.profit_margin)   over w7 as profit_margin_avg7,
    avg(d.aov)             over w7 as aov_avg7,
    avg(d.orders)          over w7 as orders_avg7,
    avg(d.cvr)             over w7 as cvr_avg7,
    avg(d.sessions)        over w7 as sessions_avg7
  from analytics.daily_summary d
  window
    wprev as (order by d.metric_date),
    w7    as (order by d.metric_date rows between 7 preceding and 1 preceding)
)
select
  w.*,

  -- ---- delta vs previous day (decimal; multiply by 100 for display) ----
  case when w.revenue_prev         > 0
       then (w.revenue         - w.revenue_prev)         / w.revenue_prev          end as revenue_delta_pct,
  case when w.cogs_prev            > 0
       then (w.cogs            - w.cogs_prev)            / w.cogs_prev             end as cogs_delta_pct,
  case when w.total_ad_spend_prev  > 0
       then (w.total_ad_spend  - w.total_ad_spend_prev)  / w.total_ad_spend_prev   end as total_ad_spend_delta_pct,
  case when w.meta_spend_prev      > 0
       then (w.meta_spend      - w.meta_spend_prev)      / w.meta_spend_prev       end as meta_spend_delta_pct,
  case when w.google_spend_prev    > 0
       then (w.google_spend    - w.google_spend_prev)    / w.google_spend_prev     end as google_spend_delta_pct,
  case when w.pinterest_spend_prev > 0
       then (w.pinterest_spend - w.pinterest_spend_prev) / w.pinterest_spend_prev  end as pinterest_spend_delta_pct,
  case when w.blended_roas_prev    > 0
       then (w.blended_roas    - w.blended_roas_prev)    / w.blended_roas_prev     end as blended_roas_delta_pct,
  -- profit can be negative; use abs(prev) so a swing from -100 to +50 reads as a positive delta_pct
  case when w.profit_prev is not null and w.profit_prev <> 0
       then (w.profit          - w.profit_prev)          / abs(w.profit_prev)      end as profit_delta_pct,
  case when w.profit_margin_prev is not null and w.profit_margin_prev <> 0
       then (w.profit_margin   - w.profit_margin_prev)   / abs(w.profit_margin_prev) end as profit_margin_delta_pct,
  case when w.aov_prev             > 0
       then (w.aov             - w.aov_prev)             / w.aov_prev              end as aov_delta_pct,
  case when w.orders_prev          > 0
       then (w.orders          - w.orders_prev)::numeric / w.orders_prev           end as orders_delta_pct,
  case when w.cvr_prev             > 0
       then (w.cvr             - w.cvr_prev)             / w.cvr_prev              end as cvr_delta_pct,
  case when w.sessions_prev        > 0
       then (w.sessions        - w.sessions_prev)::numeric / w.sessions_prev       end as sessions_delta_pct
from windowed w;

comment on view analytics.daily_summary_with_comparisons is
  'daily_summary plus prev-day, 7-day trailing average, and delta-percentage columns. Read by WF2 (daily report) and queryable by WF3 (Slack agent). All ratios and deltas are stored as decimals (0.12 = +12%), not percentages.';


-- =============================================================================
-- End 0002_summary_function.sql
-- Next migration would be 0003_*.sql. The read-only role grant lives in the
-- README setup steps (Day 4), not in this migration, because role passwords
-- belong in environment-specific configuration, not version control.
-- =============================================================================
