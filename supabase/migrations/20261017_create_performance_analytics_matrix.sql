-- Migration: Optimize get_performance_analytics_matrix RPC
-- Description:
-- Calculates independent period returns using exact exchange trading dates.
-- Optimized for high performance across daily, weekly, monthly, and yearly timeframes,
-- eliminating quadratic scans and subquery bottlenecks for multi-year ranges.

DROP FUNCTION IF EXISTS public.get_performance_analytics_matrix(
  date, date, uuid, text, integer
);

CREATE OR REPLACE FUNCTION public.get_performance_analytics_matrix(
  p_start_date date,
  p_end_date date,
  p_category_id uuid DEFAULT NULL,
  p_time_frame text DEFAULT 'weekly',
  p_period_limit integer DEFAULT 10
)
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
WITH
-- 1. Hasilkan daftar periode secara instan dan efisien sesuai timeframe yang dipilih.
-- Tidak melakukan scanning harian kuadratik untuk timeframe bulanan/tahunan.
periods AS (
  -- DAILY: Hari kerja aktif bursa
  SELECT * FROM (
    SELECT
      TO_CHAR(d.dt, 'YYYY-MM-DD') AS period_key,
      d.dt::date AS period_start,
      d.dt::date AS period_end
    FROM GENERATE_SERIES(p_start_date, p_end_date, INTERVAL '1 day') AS d(dt)
    WHERE LOWER(p_time_frame) = 'daily'
      AND EXTRACT(ISODOW FROM d.dt) BETWEEN 1 AND 5
      AND NOT EXISTS (
        SELECT 1
        FROM public.exchange_holidays eh
        WHERE eh.holiday_date = d.dt::date
      )
    ORDER BY period_key DESC
    LIMIT p_period_limit
  ) daily_periods

  UNION ALL

  -- WEEKLY: Minggu kerja per bulan menggunakan window function linear O(N) tanpa lateral self-join
  SELECT * FROM (
    SELECT
      TO_CHAR(w.month_start, 'YYYY-MM')
        || '-W'
        || w.week_number::text
        || '|'
        || TO_CHAR(MIN(w.calendar_date), 'FMDD')
        || '-'
        || TO_CHAR(MAX(w.calendar_date), 'FMDD Mon') AS period_key,
      MIN(w.calendar_date) AS period_start,
      MAX(w.calendar_date) AS period_end
    FROM (
      SELECT
        d.dt::date AS calendar_date,
        DATE_TRUNC('month', d.dt)::date AS month_start,
        (
          1 + SUM(
            CASE
              WHEN EXTRACT(ISODOW FROM d.dt) = 1
              AND EXTRACT(DAY FROM d.dt) > 1
              THEN 1
              ELSE 0
            END
          ) OVER (
            PARTITION BY DATE_TRUNC('month', d.dt)
            ORDER BY d.dt
          )
        )::integer AS week_number
      FROM GENERATE_SERIES(
        DATE_TRUNC('month', p_start_date)::date,
        (DATE_TRUNC('month', p_end_date) + INTERVAL '1 month - 1 day')::date,
        INTERVAL '1 day'
      ) AS d(dt)
      WHERE LOWER(p_time_frame) = 'weekly'
        AND EXTRACT(ISODOW FROM d.dt) BETWEEN 1 AND 5
    ) w
    WHERE LOWER(p_time_frame) = 'weekly'
    GROUP BY w.month_start, w.week_number
    HAVING MIN(w.calendar_date) <= p_end_date
      AND MAX(w.calendar_date) >= p_start_date
    ORDER BY period_start DESC
    LIMIT p_period_limit
  ) weekly_periods

  UNION ALL

  -- MONTHLY: Bulan-bulan antara p_start_date dan p_end_date
  SELECT
    TO_CHAR(m.dt, 'YYYY-MM') AS period_key,
    m.dt::date AS period_start,
    (m.dt + INTERVAL '1 month - 1 day')::date AS period_end
  FROM GENERATE_SERIES(
    DATE_TRUNC('month', p_start_date)::date,
    DATE_TRUNC('month', p_end_date)::date,
    INTERVAL '1 month'
  ) AS m(dt)
  WHERE LOWER(p_time_frame) = 'monthly'

  UNION ALL

  -- YEARLY: Tahun-tahun antara p_start_date dan p_end_date
  SELECT
    TO_CHAR(y.dt, 'YYYY') AS period_key,
    y.dt::date AS period_start,
    (y.dt + INTERVAL '1 year - 1 day')::date AS period_end
  FROM GENERATE_SERIES(
    DATE_TRUNC('year', p_start_date)::date,
    DATE_TRUNC('year', p_end_date)::date,
    INTERVAL '1 year'
  ) AS y(dt)
  WHERE LOWER(p_time_frame) = 'yearly'
),

-- 2. Batas kalender hari bursa: hanya butuh mundur maksimal 20 hari dari periode pertama
-- untuk mendapatkan baseline hari bursa aktif terakhir sebelum periode awal.
calendar_bounds AS (
  SELECT
    (COALESCE(MIN(period_start), p_start_date) - INTERVAL '20 days')::date AS cal_start,
    p_end_date AS cal_end
  FROM periods
),

-- 3. Daftar hari bursa aktif yang relevan
trading_days AS (
  SELECT d.dt::date AS calendar_date
  FROM calendar_bounds cb
  CROSS JOIN LATERAL GENERATE_SERIES(cb.cal_start, cb.cal_end, INTERVAL '1 day') AS d(dt)
  WHERE EXTRACT(ISODOW FROM d.dt) BETWEEN 1 AND 5
    AND NOT EXISTS (
      SELECT 1
      FROM public.exchange_holidays eh
      WHERE eh.holiday_date = d.dt::date
    )
),

-- 4. Tentukan tanggal akhir bursa (end_date) dan baseline bursa (baseline_date) untuk setiap periode
period_dates AS (
  SELECT
    p.period_key,
    p.period_start,
    p.period_end,

    (
      SELECT MAX(td.calendar_date)
      FROM trading_days td
      WHERE td.calendar_date >= p.period_start
        AND td.calendar_date <= LEAST(p.period_end, p_end_date)
    ) AS end_date,

    (
      SELECT MAX(td.calendar_date)
      FROM trading_days td
      WHERE td.calendar_date < p.period_start
    ) AS baseline_date

  FROM periods p
),

-- 5. Filter hanya periode yang data record-nya sudah tersedia pada end_date
available_periods AS (
  SELECT pd.*
  FROM period_dates pd
  WHERE pd.end_date IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.rd_records r
      WHERE r.date = pd.end_date
    )
),

-- 6. Target reksa dana yang dianalisis
target_items AS (
  SELECT
    i.id AS item_id,
    i.name AS item_name,
    c.id AS category_id,
    c.name AS category_name
  FROM public.rd_items i
  JOIN public.rd_categories c
    ON c.id = i.category_id
  WHERE p_category_id IS NULL
     OR c.id = p_category_id
),

-- 7. Gabungkan item dengan periode dan ambil NAV baseline serta NAV akhir
matrix AS (
  SELECT
    ti.item_id,
    ti.item_name,
    ti.category_id,
    ti.category_name,
    ap.period_key,

    ap.baseline_date,
    ap.end_date,

    baseline_record.nav_1d AS baseline_nav,
    end_record.nav_1d AS end_nav

  FROM target_items ti
  CROSS JOIN available_periods ap

  LEFT JOIN public.rd_records baseline_record
    ON baseline_record.item_id = ti.item_id
   AND baseline_record.date = ap.baseline_date
   AND baseline_record.nav_1d > 0

  LEFT JOIN public.rd_records end_record
    ON end_record.item_id = ti.item_id
   AND end_record.date = ap.end_date
   AND end_record.nav_1d > 0
)

-- 8. Hasil akhir dalam format JSONB
SELECT COALESCE(
  JSONB_AGG(
    JSONB_BUILD_OBJECT(
      'item_id', item_id,
      'item_name', item_name,
      'category_id', category_id,
      'category_name', category_name,
      'period', period_key,
      'baseline_date', TO_CHAR(baseline_date, 'YYYY-MM-DD'),
      'baseline_nav', baseline_nav,
      'end_date', TO_CHAR(end_date, 'YYYY-MM-DD'),
      'end_nav', end_nav
    )
    ORDER BY period_key, item_id
  ),
  '[]'::jsonb
)
FROM matrix;
$$;

COMMENT ON FUNCTION public.get_performance_analytics_matrix(
  date, date, uuid, text, integer
) IS
  'Calculates independent mutual fund returns using exact exchange trading dates for daily, custom weekly, monthly, and yearly periods (optimized).';
