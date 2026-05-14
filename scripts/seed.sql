-- =============================================================================
-- scripts/seed.sql
-- -----------------------------------------------------------------------------
-- Seeds 8 days of test data — 2026-05-05 (Tue) through 2026-05-12 (Tue) —
-- across the four raw platform tables, then calls
-- analytics.refresh_daily_summary() for each date so daily_summary is
-- populated with derived metrics and is_complete = true.
--
-- This script is NOT a migration. It is rerunnable: every INSERT uses
-- ON CONFLICT (metric_date) DO UPDATE so you can tweak numbers and reapply.
-- After a successful run you should see 8 rows in analytics.daily_summary,
-- all with is_complete = true and one (2026-05-09) with negative profit.
--
-- Numbers were chosen to land in:
--   revenue        €3,920 – €6,480       (target: €3–8k)
--   blended_roas    1.94  –  2.78        (target: 1.8 – 3.5)
--   profit_margin  -1.5%  – +18.8%       (target: 5–20%, with one neg day)
--   aov            €82.50 – €88.96
--   cvr             1.9%  –  2.6%
--
-- Verification table (recompute after any edit):
--
--   date        rev      cogs     ord  sess   meta   goog   pin    tspd   roas   profit   margin
--   2026-05-05  4250.00  1830.50  51   2150   820    610    215    1645   2.58    774.50  +18.2%
--   2026-05-06  5120.00  2354.40  62   2480   905    695    245    1845   2.78    920.60  +18.0%
--   2026-05-07  4830.00  2076.90  58   2620  1050    820    290    2160   2.24    593.10  +12.3%
--   2026-05-08  6480.00  2851.20  78   3050  1180    910    320    2410   2.69   1218.80  +18.8%
--   2026-05-09  3920.00  1960.00  46   2280  1010    750    260    2020   1.94    -60.00   -1.5%   <- negative
--   2026-05-10  4180.00  1839.20  49   2350   950    720    255    1925   2.17    415.80   +9.9%
--   2026-05-11  5640.00  2425.20  68   2720  1050    820    285    2155   2.62   1059.80  +18.8%
--   2026-05-12  5980.00  2632.00  72   2850  1120    860    295    2275   2.63   1073.00  +17.9%
-- =============================================================================

begin;

-- ---- shopify_daily ----------------------------------------------------------
insert into analytics.shopify_daily (metric_date, revenue, cogs, orders, sessions) values
  ('2026-05-05', 4250.00, 1830.50, 51, 2150),
  ('2026-05-06', 5120.00, 2354.40, 62, 2480),
  ('2026-05-07', 4830.00, 2076.90, 58, 2620),
  ('2026-05-08', 6480.00, 2851.20, 78, 3050),
  ('2026-05-09', 3920.00, 1960.00, 46, 2280),
  ('2026-05-10', 4180.00, 1839.20, 49, 2350),
  ('2026-05-11', 5640.00, 2425.20, 68, 2720),
  ('2026-05-12', 5980.00, 2632.00, 72, 2850)
on conflict (metric_date) do update set
  revenue  = excluded.revenue,
  cogs     = excluded.cogs,
  orders   = excluded.orders,
  sessions = excluded.sessions;

-- ---- meta_daily -------------------------------------------------------------
insert into analytics.meta_daily (metric_date, spend, impressions, clicks) values
  ('2026-05-05',  820.00,  42500, 380),
  ('2026-05-06',  905.00,  46800, 420),
  ('2026-05-07', 1050.00,  58000, 540),
  ('2026-05-08', 1180.00,  64000, 590),
  ('2026-05-09', 1010.00,  55000, 480),
  ('2026-05-10',  950.00,  52000, 455),
  ('2026-05-11', 1050.00,  57000, 510),
  ('2026-05-12', 1120.00,  60500, 545)
on conflict (metric_date) do update set
  spend       = excluded.spend,
  impressions = excluded.impressions,
  clicks      = excluded.clicks;

-- ---- google_daily -----------------------------------------------------------
insert into analytics.google_daily (metric_date, spend, impressions, clicks) values
  ('2026-05-05', 610.00, 18900, 290),
  ('2026-05-06', 695.00, 21200, 325),
  ('2026-05-07', 820.00, 24800, 395),
  ('2026-05-08', 910.00, 27500, 420),
  ('2026-05-09', 750.00, 22500, 370),
  ('2026-05-10', 720.00, 22000, 360),
  ('2026-05-11', 820.00, 24500, 390),
  ('2026-05-12', 860.00, 25800, 415)
on conflict (metric_date) do update set
  spend       = excluded.spend,
  impressions = excluded.impressions,
  clicks      = excluded.clicks;

-- ---- pinterest_daily --------------------------------------------------------
insert into analytics.pinterest_daily (metric_date, spend, impressions, clicks) values
  ('2026-05-05', 215.00, 68000, 140),
  ('2026-05-06', 245.00, 72000, 155),
  ('2026-05-07', 290.00, 85000, 180),
  ('2026-05-08', 320.00, 92000, 195),
  ('2026-05-09', 260.00, 78000, 165),
  ('2026-05-10', 255.00, 76000, 160),
  ('2026-05-11', 285.00, 82000, 175),
  ('2026-05-12', 295.00, 84000, 180)
on conflict (metric_date) do update set
  spend       = excluded.spend,
  impressions = excluded.impressions,
  clicks      = excluded.clicks;

-- ---- compute daily_summary --------------------------------------------------
-- One call per date, in chronological order. Each call upserts one
-- daily_summary row from the four raw rows above and sets is_complete = true
-- (because all four raw rows now exist for each date).
select analytics.refresh_daily_summary('2026-05-05');
select analytics.refresh_daily_summary('2026-05-06');
select analytics.refresh_daily_summary('2026-05-07');
select analytics.refresh_daily_summary('2026-05-08');
select analytics.refresh_daily_summary('2026-05-09');
select analytics.refresh_daily_summary('2026-05-10');
select analytics.refresh_daily_summary('2026-05-11');
select analytics.refresh_daily_summary('2026-05-12');

commit;

-- =============================================================================
-- Post-run verification (run these manually after the script):
--
--   select count(*) from analytics.daily_summary;
--   -- expect: 8
--
--   select metric_date, revenue, blended_roas, profit, profit_margin, is_complete
--     from analytics.daily_summary
--    order by metric_date;
--   -- expect: 8 rows, all is_complete = true, one negative profit (2026-05-09),
--   --        ROAS values between 1.94 and 2.78.
--
--   select metric_date, revenue, revenue_prev, revenue_avg7, revenue_delta_pct
--     from analytics.daily_summary_with_comparisons
--    order by metric_date;
--   -- expect: row 1 has NULL prev / avg7 (no history); later rows have values.
-- =============================================================================
