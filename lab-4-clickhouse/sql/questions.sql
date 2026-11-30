-- 1. Как меняется выручка по месяцам?
SELECT toStartOfMonth(event_time) AS month,
       round(sumIf(toFloat64(amount), event_type = 'purchase') / 1e6, 1) AS gross_mln,
       round(sumIf(toFloat64(amount), event_type = 'refund') / 1e6, 1) AS refunds_mln,
       uniqExactIf(order_id, event_type = 'purchase') AS orders,
       round(sumIf(toFloat64(amount), event_type = 'purchase') / orders) AS avg_check
FROM shop.events
WHERE event_type IN ('purchase', 'refund') AND event_time >= '2026-08-01 00:00:00' AND event_time < '2026-11-01 00:00:00'
GROUP BY month ORDER BY month;

-- 2. Где теряются покупатели в воронке?
SELECT event_type, uniqMerge(sessions) AS sessions,
       round(100 * sessions / first_value(sessions) OVER (ORDER BY event_type), 2) AS pct_of_visits,
       round(100 * sessions / lagInFrame(sessions, 1, sessions) OVER (ORDER BY event_type), 1) AS pct_of_prev_step
FROM shop.funnel_hourly
WHERE event_type != 'refund' AND hour >= '2026-10-19 00:00:00' AND hour < '2026-11-18 00:00:00'
GROUP BY event_type ORDER BY event_type;

-- 3. Какие каналы приносят больше денег на сессию?
SELECT f.channel, f.visits, round(100 * f.buyers / f.visits, 2) AS conversion_pct,
       round(s.revenue / 1e6, 1) AS revenue_mln, round(s.revenue / f.visits) AS revenue_per_session
FROM (
    SELECT channel, uniqMergeIf(sessions, event_type = 'view_product') AS visits, uniqMergeIf(sessions, event_type = 'purchase') AS buyers
    FROM shop.funnel_hourly WHERE hour >= '2026-10-19 00:00:00' AND hour < '2026-11-18 00:00:00' GROUP BY channel
) AS f
INNER JOIN (
    SELECT channel, sum(toFloat64(amount)) AS revenue FROM shop.events
    WHERE event_type = 'purchase' AND event_time >= '2026-10-19 00:00:00' AND event_time < '2026-11-18 00:00:00' GROUP BY channel
) AS s ON f.channel = s.channel
ORDER BY revenue_per_session DESC;

-- 4. Какие категории дают выручку, а какие прибыль? Где много возвратов?
SELECT category, round(gross / 1e6, 1) AS revenue_mln, round((gross - c) / 1e6, 1) AS profit_mln,
       round(100 * (gross - c) / gross, 1) AS margin_pct, round(100 * refunds / gross, 1) AS refund_pct
FROM (
    SELECT category, sumIf(toFloat64(amount), event_type = 'purchase') AS gross, sumIf(toFloat64(cost), event_type = 'purchase') AS c,
           sumIf(toFloat64(amount), event_type = 'refund') AS refunds
    FROM shop.events
    WHERE event_type IN ('purchase', 'refund') AND event_time >= '2026-08-01 00:00:00' AND event_time < '2026-11-01 00:00:00'
    GROUP BY category
)
ORDER BY profit_mln DESC LIMIT 8;

-- 5. Окупилась ли распродажа 9–11 ноября по сравнению с тремя такими же днями неделей раньше?
SELECT if(toDate(event_time) >= '2026-11-09', 'распродажа 9-11.11', 'база 2-4.11') AS period,
       uniqExact(order_id) AS orders, round(sum(toFloat64(amount)) / 1e6, 1) AS revenue_mln,
       round(sum(toFloat64(amount)) / orders) AS avg_check,
       round((sum(toFloat64(amount)) - sum(toFloat64(cost))) / 1e6, 2) AS profit_mln,
       round(100 * (1 - sum(toFloat64(cost)) / sum(toFloat64(amount))), 1) AS margin_pct
FROM shop.events
WHERE event_type = 'purchase' AND (toDate(event_time) BETWEEN '2026-11-02' AND '2026-11-04' OR toDate(event_time) BETWEEN '2026-11-09' AND '2026-11-11')
GROUP BY period ORDER BY period;

-- 6. Был ли сбой оплаты: доля оплат после начала оформления 21.10 по часам
SELECT toHour(hour) AS h,
       round(100 * uniqMergeIf(sessions, event_type = 'purchase' AND device = 'Мобильный') / uniqMergeIf(sessions, event_type = 'begin_checkout' AND device = 'Мобильный'), 1) AS mobile_pct,
       round(100 * uniqMergeIf(sessions, event_type = 'purchase' AND device = 'Десктоп') / uniqMergeIf(sessions, event_type = 'begin_checkout' AND device = 'Десктоп'), 1) AS desktop_pct
FROM shop.funnel_hourly
WHERE event_type IN ('begin_checkout', 'purchase') AND toDate(hour) = '2026-10-21' AND toHour(hour) BETWEEN 11 AND 22
GROUP BY h ORDER BY h;

-- 7. Сколько выручки приносят повторные покупатели?
SELECT if(rn = 1, 'первая покупка', 'повторная покупка') AS kind, count() AS orders, uniqExact(user_id) AS buyers,
       round(sum(revenue) / 1e6, 1) AS revenue_mln, round(100 * sum(revenue) / sum(sum(revenue)) OVER (), 1) AS revenue_pct
FROM (
    SELECT user_id, order_id, revenue, row_number() OVER (PARTITION BY user_id ORDER BY t) AS rn
    FROM (
        SELECT user_id, order_id, min(event_time) AS t, sum(toFloat64(amount)) AS revenue
        FROM shop.events WHERE event_type = 'purchase' AND event_time < '2026-11-18 00:00:00' GROUP BY user_id, order_id
    )
)
GROUP BY kind ORDER BY kind;
