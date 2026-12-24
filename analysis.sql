-- Zippto Night Owl | DuckDB analysis queries
-- Run from the repository root after: python src/clean_and_analyze.py
-- Definitions: night = local hour 00:00-03:59; launch >= 2026-09-28 00:00 IST.
-- Refunds are linked to the original order and assigned to its city/time cohort.

CREATE OR REPLACE VIEW cleaned_orders AS
SELECT * FROM read_csv_auto('data/processed/cleaned_orders.csv', header=true);

CREATE OR REPLACE VIEW stores AS
SELECT * FROM read_csv_auto('data/raw/stores.csv', header=true);

CREATE OR REPLACE VIEW experiment_assignment AS
SELECT * FROM read_csv_auto('data/raw/experiment_assignment.csv', header=true);

CREATE OR REPLACE VIEW rider_costs AS
SELECT * FROM read_csv_auto('data/raw/cost_rider_by_hour.csv', header=true);

CREATE OR REPLACE VIEW raw_orders AS
SELECT * FROM read_csv_auto('data/raw/orders.csv', header=true);

CREATE OR REPLACE VIEW launch_orders AS
SELECT
    o.*,
    0.22 * (o.gmv - o.discount + o.refund_gmv) + o.delivery_fee AS net_revenue,
    r.rider_cost_per_order,
    7.0 AS packaging_cost
FROM cleaned_orders o
JOIN rider_costs r USING (hour)
WHERE o.is_since_launch = true;

-- Q1. Cleaned delivered orders across all 16 weeks.
SELECT COUNT(*) AS cleaned_delivered_orders
FROM cleaned_orders;

-- Q2. Net GMV by city since launch; refund GMV is negative and linked to original orders.
SELECT city, SUM(gmv + refund_gmv) AS net_gmv_inr
FROM launch_orders
GROUP BY city
ORDER BY net_gmv_inr DESC;

-- Q3. Night orders as a percentage of delivered orders since launch.
SELECT
    100.0 * COUNT(*) FILTER (WHERE period = 'night') / COUNT(*) AS night_order_share_pct
FROM launch_orders;

-- Q4. Average order value (gross GMV) for night and day orders.
SELECT period, AVG(gmv) AS average_order_value_inr
FROM launch_orders
GROUP BY period
ORDER BY period;

-- Q5. On-time percentage: delivered_minutes <= promised_minutes.
SELECT
    period,
    100.0 * AVG(CASE WHEN delivered_minutes <= promised_minutes THEN 1.0 ELSE 0.0 END) AS on_time_pct
FROM launch_orders
GROUP BY period
ORDER BY period;

-- Q6. Contribution margin per delivered order.
-- Fixed store cost is included for every night-enabled store-night in the service period,
-- including store-nights with zero orders. Service period ends on the final delivered date.
WITH service_period AS (
    SELECT
        DATE '2026-09-28' AS start_date,
        MAX(CAST(local_date AS DATE)) AS end_date,
        DATE_DIFF('day', DATE '2026-09-28', MAX(CAST(local_date AS DATE))) + 1 AS service_nights
    FROM launch_orders
),
fixed_cost AS (
    SELECT
        COUNT(*) * (SELECT service_nights FROM service_period) * 2300.0 AS total_night_store_cost
    FROM stores
    WHERE CAST(night_enabled AS BOOLEAN) = TRUE
),
period_costs AS (
    SELECT
        period,
        COUNT(*) AS delivered_orders,
        SUM(net_revenue - rider_cost_per_order - packaging_cost) AS contribution_before_store_cost
    FROM launch_orders
    GROUP BY period
)
SELECT
    p.period,
    (p.contribution_before_store_cost -
        CASE WHEN p.period = 'night' THEN f.total_night_store_cost ELSE 0 END
    ) / p.delivered_orders AS contribution_margin_per_order_inr
FROM period_costs p
CROSS JOIN fixed_cost f
ORDER BY p.period;

-- Q7. City with the most negative contribution margin per night order.
WITH service_period AS (
    SELECT DATE_DIFF('day', DATE '2026-09-28', MAX(CAST(local_date AS DATE))) + 1 AS service_nights
    FROM launch_orders
),
city_night_orders AS (
    SELECT
        city,
        COUNT(*) AS night_orders,
        SUM(net_revenue - rider_cost_per_order - packaging_cost) AS contribution_before_store_cost
    FROM launch_orders
    WHERE period = 'night'
    GROUP BY city
),
night_stores_by_city AS (
    SELECT city, COUNT(*) AS night_enabled_stores
    FROM stores
    WHERE CAST(night_enabled AS BOOLEAN) = TRUE
    GROUP BY city
)
SELECT
    c.city,
    (c.contribution_before_store_cost -
        COALESCE(s.night_enabled_stores, 0) * p.service_nights * 2300.0
    ) / c.night_orders AS night_contribution_margin_per_order_inr
FROM city_night_orders c
LEFT JOIN night_stores_by_city s USING (city)
CROSS JOIN service_period p
ORDER BY night_contribution_margin_per_order_inr ASC
LIMIT 1;

-- Q8. Night repeat rate among customers with at least one night order.
WITH per_customer AS (
    SELECT customer_id, COUNT(*) AS night_orders
    FROM launch_orders
    WHERE period = 'night'
    GROUP BY customer_id
)
SELECT
    100.0 * COUNT(*) FILTER (WHERE night_orders >= 2) / COUNT(*) AS night_repeat_rate_pct,
    COUNT(*) FILTER (WHERE night_orders >= 2) AS repeat_customers,
    COUNT(*) AS night_customers
FROM per_customer;

-- Q9. Refunded GMV as a percentage of GMV, assigned to the original order's period.
SELECT
    period,
    100.0 * (-SUM(refund_gmv)) / SUM(gmv) AS refund_rate_pct
FROM launch_orders
GROUP BY period
ORDER BY period;

-- Q10. Number of duplicate transaction rows removed (one retained per repeated order_id).
SELECT SUM(row_count - 1) AS duplicate_rows_removed
FROM (
    SELECT order_id, COUNT(*) AS row_count
    FROM raw_orders
    GROUP BY order_id
    HAVING COUNT(*) > 1
);

-- Q11. Raw rows whose timestamp string is explicitly UTC-stamped with Z.
SELECT COUNT(*) AS utc_stamped_raw_rows
FROM raw_orders
WHERE RIGHT(created_at, 1) = 'Z';

-- Q12. Night orders per assigned user; all assigned users remain in the denominator.
WITH night_order_counts AS (
    SELECT customer_id, COUNT(*) AS night_orders
    FROM launch_orders
    WHERE period = 'night'
    GROUP BY customer_id
),
arm_rates AS (
    SELECT
        e.experiment_group,
        COUNT(*) AS assigned_users,
        SUM(COALESCE(n.night_orders, 0)) AS night_orders,
        1.0 * SUM(COALESCE(n.night_orders, 0)) / COUNT(*) AS night_orders_per_assigned_user
    FROM experiment_assignment e
    LEFT JOIN night_order_counts n USING (customer_id)
    GROUP BY e.experiment_group
)
SELECT
    *,
    100.0 * (
        (SELECT night_orders_per_assigned_user FROM arm_rates WHERE experiment_group = 'free_delivery')
        / (SELECT night_orders_per_assigned_user FROM arm_rates WHERE experiment_group = 'control') - 1
    ) AS free_delivery_lift_pct
FROM arm_rates
ORDER BY experiment_group;
