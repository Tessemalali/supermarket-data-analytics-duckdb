/*
===============================================================================
PROJECT: SUPERMARKET SALES AND CUSTOMER ANALYTICS
DATABASE: DuckDB | LANGUAGE: SQL
===============================================================================
OVERVIEW
Analyze supermarket transactions to understand sales performance, forecast
revenue and demand, segment customers, evaluate inactivity, identify product
category associations, and assess gross profitability.

BUSINESS OBJECTIVES
1. Explore data coverage and quality.
2. Rank product categories by sales.
3. Forecast the next six months of sales and units.
4. Segment customers with recency, frequency, and monetary metrics.
5. Measure inactivity-based customer churn and identify win-back candidates.
6. Measure customer-level category affinity.
7. Analyze revenue, COGS, gross profit, discounts, and category profitability.

SKILLS: CTEs, aggregations, date functions, filtering, window functions,
self-joins, conditional logic, customer metrics, and financial analysis.

INPUT: supermarket_large_dataset.csv
RUN from the directory containing the CSV:
    duckdb supermarket.db < supermarket_business_analytics_documented.sql

ASSUMPTIONS
- Each source row represents a transaction line item.
- Completed transactions represent finalized purchases.
- net_sales is revenue after applicable discounts.
- gross_profit represents net_sales less cost_of_goods_sold.
- Dates and customer identifiers are consistent.
- No actual output results are claimed in this documented script.
===============================================================================
*/

-- =============================================================================
-- SECTION 0: DATA LOADING AND PREPARATION
-- =============================================================================
/*
OBJECTIVE: Import the CSV into DuckDB and create a reusable completed-sales view.
WHY: Most business metrics should exclude transactions not marked Completed.
CREATE OR REPLACE TABLE overwrites the existing sales table when rerun.
read_csv_auto detects column types; sample_size = -1 inspects all rows.
A VIEW is a saved query, not a separate physical copy of the data.
*/
CREATE OR REPLACE TABLE sales AS
SELECT * FROM read_csv_auto('supermarket_large_dataset.csv', sample_size = -1);

CREATE OR REPLACE VIEW completed AS
SELECT * FROM sales WHERE payment_status = 'Completed';

-- =============================================================================
-- SECTION 1: EXPLORATORY DATA ANALYSIS (EDA)
-- =============================================================================
/*
BUSINESS QUESTIONS: How large is the dataset? What period does it cover?
Which categories drive sales? Are basket IDs consistently assigned?
COUNT(*) counts line items, not necessarily distinct shopping trips.
Distinct counts measure customer, product, and store coverage.
MIN/MAX identify the available transaction date range.
*/
SELECT COUNT(*) AS line_items,
       COUNT(DISTINCT customer_id) AS customers,
       COUNT(DISTINCT product_id) AS products,
       COUNT(DISTINCT store_id) AS stores,
       MIN(transaction_date) AS first_date,
       MAX(transaction_date) AS last_date
FROM sales;

/*
DATA QUALITY: Detect basket IDs associated with multiple customers.
GROUP BY collects rows per basket; HAVING selects baskets with more than
one distinct customer; outer COUNT returns the number of suspicious baskets.
A nonzero result deserves investigation. If IDs are reused across dates or
stores, a composite basket key may be needed instead.
*/
SELECT COUNT(*) AS mixed_baskets
FROM (SELECT basket_id FROM sales
      GROUP BY basket_id HAVING COUNT(DISTINCT customer_id) > 1);

/*
CATEGORY SALES: Sum completed units and net sales by product category.
ORDER BY DESC identifies the largest revenue categories; LIMIT 10 returns
only the leaders. High revenue does not necessarily imply high profit.
Useful for category reviews, marketing priorities, and inventory planning.
*/
SELECT product_category,
       SUM(quantity) AS units,
       ROUND(SUM(net_sales), 2) AS net_sales
FROM completed
GROUP BY product_category
ORDER BY net_sales DESC
LIMIT 10;

-- =============================================================================
-- SECTION 2: SALES AND DEMAND FORECAST
-- =============================================================================
/*
OBJECTIVE: Estimate six upcoming months of revenue and unit demand.
METHOD: Forecast for a future month = corresponding month last year
multiplied by recent 12-month / prior 12-month growth factor.

monthly: aggregates completed revenue and units by calendar month.
ranked: numbers available months from newest to oldest with ROW_NUMBER.
growth: compares latest 12 monthly totals against the preceding 12 totals.
final SELECT: takes historical months 7-12 and shifts them forward one year.
CROSS JOIN attaches the single set of growth factors to each forecast month.

EXAMPLE (illustrative only): Last-year monthly revenue $100,000, recent-year
revenue $1.2m, previous-year revenue $1.0m -> factor 1.2 -> forecast $120,000.

LIMITATIONS: Requires sufficient consecutive monthly observations (ideally
24 complete months), no missing months, and nonzero comparison denominators.
The latest month should be complete. This is a simple seasonal projection,
not a statistical confidence interval or machine-learning forecast.
Promotions, disruptions, and changing demand are not modeled explicitly.
*/
WITH monthly AS (
    SELECT DATE_TRUNC('month', transaction_date) AS month,
           SUM(net_sales) AS net_sales,
           SUM(quantity) AS units
    FROM completed
    GROUP BY 1
),
ranked AS (
    SELECT *, ROW_NUMBER() OVER (ORDER BY month DESC) AS months_ago
    FROM monthly
),
growth AS (
    SELECT SUM(net_sales) FILTER (WHERE months_ago <= 12)
             / SUM(net_sales) FILTER (WHERE months_ago BETWEEN 13 AND 24) AS sales_g,
           SUM(units) FILTER (WHERE months_ago <= 12)
             / SUM(units) FILTER (WHERE months_ago BETWEEN 13 AND 24) AS units_g
    FROM ranked
)
SELECT CAST(r.month + INTERVAL 1 YEAR AS DATE) AS forecast_month,
       ROUND(r.net_sales * g.sales_g, 2) AS forecast_sales,
       ROUND(r.units * g.units_g, 2) AS forecast_units
FROM ranked r CROSS JOIN growth g
WHERE r.months_ago BETWEEN 7 AND 12
ORDER BY forecast_month;

-- =============================================================================
-- SECTION 3: CUSTOMER SEGMENTATION (RFM)
-- =============================================================================
/*
OBJECTIVE: Group customers by Recency, Frequency, and Monetary value.
Recency = days since customer's latest purchase, measured relative to the
latest completed transaction in the dataset (lower is more recent).
Frequency = COUNT(*) of completed line items for that customer.
Monetary = total completed net sales for that customer.

IMPORTANT: Because rows are line items, frequency is not necessarily the
number of shopping visits. COUNT(DISTINCT basket_id) could represent visits
if basket IDs uniquely identify transactions.

NTILE(4) ranks customers into spending quartiles; 4 is highest spend.
The CASE statement defines five rule-based behavioral segments:
- Loyal: active within 180 days and frequency >= 3.
- Developing: active within 180 days and frequency = 2.
- Recent one-time: active within 180 days and frequency = 1.
- At risk repeat: inactive > 180 days and frequency >= 2.
- Lapsed one-time: inactive > 180 days and frequency = 1.
These are analyst-selected cutoffs, not universal industry standards.
The one-time labels refer to line-item counts in this implementation.
Potential uses: personalized outreach, loyalty offers, and reactivation.
*/
CREATE OR REPLACE TABLE rfm AS
WITH base AS (
    SELECT customer_id,
           DATE_DIFF('day', MAX(transaction_date),
                     (SELECT MAX(transaction_date) FROM completed)) AS recency,
           COUNT(*) AS frequency,
           SUM(net_sales) AS monetary
    FROM completed
    GROUP BY customer_id
)
SELECT *,
       NTILE(4) OVER (ORDER BY monetary, customer_id) AS value_quartile,
       CASE WHEN recency <= 180 AND frequency >= 3 THEN 'Loyal'
            WHEN recency <= 180 AND frequency = 2 THEN 'Developing'
            WHEN recency <= 180 THEN 'Recent one-time'
            WHEN frequency >= 2 THEN 'At risk repeat'
            ELSE 'Lapsed one-time' END AS segment
FROM base;

/*
SEGMENT SUMMARY: Count customers and compute mean recency, frequency,
and historical spend for each segment. ORDER BY avg_spend ranks segments
by average customer spend, NOT by total segment revenue.
*/
SELECT segment,
       COUNT(*) AS customers,
       ROUND(AVG(recency)) AS avg_recency_days,
       ROUND(AVG(frequency), 2) AS avg_purchases,
       ROUND(AVG(monetary), 2) AS avg_spend
FROM rfm
GROUP BY segment
ORDER BY avg_spend DESC;

-- =============================================================================
-- SECTION 4: CUSTOMER CHURN
-- =============================================================================
/*
OBJECTIVE: Estimate the share of previously active customers with no
completed purchases in the final 180 days of observed data.
cutoff: latest completed transaction date minus 180 days.
history: counts line items on/before cutoff and after cutoff by customer.
Only customers with past_purchases > 0 are included in the churn denominator.

CHURN % = 100 * (customers with zero later purchases / eligible customers).
CASE produces 1 for inactive customers and 0 otherwise; AVG computes share.
LEAST(past_purchases,4) groups history as 1, 2, 3, or 4+ line items.
This measures observed inactivity, not permanent loss or why customers left.
It also counts line items rather than unique baskets or shopping occasions.
*/
WITH cutoff AS (
    SELECT MAX(transaction_date) - INTERVAL 180 DAY AS d FROM completed
),
history AS (
    SELECT customer_id,
           COUNT(*) FILTER (WHERE transaction_date <= d) AS past_purchases,
           COUNT(*) FILTER (WHERE transaction_date > d) AS later_purchases
    FROM completed CROSS JOIN cutoff
    GROUP BY customer_id
)
SELECT LEAST(past_purchases, 4) AS past_purchases_capped_at_4,
       COUNT(*) AS customers,
       ROUND(100.0 * AVG(CASE WHEN later_purchases = 0 THEN 1 ELSE 0 END), 1) AS churn_percent
FROM history
WHERE past_purchases > 0
GROUP BY 1
ORDER BY 1;

/*
WIN-BACK LIST: Find the 20 highest-spending customers in value quartile 4
whose last completed purchase was over 180 days ago.
This supports prioritizing personalized reactivation efforts, but does not
predict the probability of return or guarantee recoverable revenue.
*/
SELECT customer_id, recency, frequency, ROUND(monetary, 2) AS monetary
FROM rfm
WHERE recency > 180 AND value_quartile = 4
ORDER BY monetary DESC
LIMIT 20;

-- =============================================================================
-- SECTION 5: CATEGORY AFFINITY (CUSTOMER-LEVEL ASSOCIATIONS)
-- =============================================================================
/*
OBJECTIVE: Find product categories purchased by the same customers.
items: one unique customer/category pair, avoiding repeat category counts.
total: number of customers represented in items.
singles: number of customers buying each category.
pairs: self-join items on customer ID; category_a < category_b avoids
self-pairs and reverse duplicates. Retain pairs shared by >=100 customers.

SUPPORT(A,B) = customers buying both / total customers.
CONFIDENCE(A->B) = customers buying both / customers buying A.
LIFT(A,B) = support(A,B) / [support(A) * support(B)].
Lift > 1 suggests positive association relative to independence; lift = 1
suggests independence; lift < 1 suggests less co-occurrence than expected.
Confidence is directional; this query reports A->B only.

IMPORTANT: This is CUSTOMER-level affinity across all observed history,
not same-basket market basket analysis. It does not prove causation.
For true basket analysis, join categories within the same unique basket.
*/
WITH items AS (
    SELECT DISTINCT customer_id, product_category FROM completed
),
total AS (SELECT COUNT(DISTINCT customer_id) AS n FROM items),
singles AS (
    SELECT product_category, COUNT(*) AS c FROM items GROUP BY 1
),
pairs AS (
    SELECT a.product_category AS category_a,
           b.product_category AS category_b,
           COUNT(*) AS both_count
    FROM items a
    JOIN items b
      ON a.customer_id = b.customer_id
     AND a.product_category < b.product_category
    GROUP BY 1, 2
    HAVING COUNT(*) >= 100
)
SELECT p.category_a, p.category_b, p.both_count,
       ROUND(p.both_count / t.n, 4) AS support,
       ROUND(p.both_count / sa.c, 4) AS confidence_a_to_b,
       ROUND(p.both_count * t.n / (sa.c * sb.c), 3) AS lift
FROM pairs p
JOIN singles sa ON sa.product_category = p.category_a
JOIN singles sb ON sb.product_category = p.category_b
CROSS JOIN total t
ORDER BY lift DESC
LIMIT 20;

-- =============================================================================
-- SECTION 6: REVENUE AND GROSS PROFITABILITY
-- =============================================================================
/*
OBJECTIVE: Evaluate financial performance at monthly, discount, and category
levels. Revenue = net sales; COGS = direct cost of goods sold;
gross profit = revenue - COGS; gross margin % = 100 * gross profit / revenue.
Gross profit is not net income: operating expenses, interest, and taxes
are not deducted. All ratios assume nonzero revenue denominators.
*/

/*
MONTHLY FINANCIALS: Group completed sales by calendar month to compare
revenue, COGS, gross profit, and gross margin over time.
A high-revenue month can still have a relatively weak margin.
Use for budget monitoring, seasonal reviews, and cost investigations.
*/
SELECT DATE_TRUNC('month', transaction_date) AS month,
       ROUND(SUM(net_sales), 2) AS revenue,
       ROUND(SUM(cost_of_goods_sold), 2) AS cogs,
       ROUND(SUM(gross_profit), 2) AS gross_profit,
       ROUND(100 * SUM(gross_profit) / SUM(net_sales), 2) AS margin_percent
FROM completed
GROUP BY 1
ORDER BY 1;

/*
DISCOUNT ANALYSIS: Compare line-item counts, average units per line, and
gross margin at each discount percentage. This can guide promotional reviews.
Observed associations do NOT establish that discounts caused changes in
volume or margin; category mix, seasonality, and product costs also matter.
*/
SELECT discount_percent,
       COUNT(*) AS line_items,
       ROUND(AVG(quantity), 2) AS avg_units,
       ROUND(100 * SUM(gross_profit) / SUM(net_sales), 2) AS margin_percent
FROM completed
GROUP BY discount_percent
ORDER BY discount_percent;

/*
CATEGORY PROFIT RANKING: Aggregate gross profit and margin by category.
RANK() orders categories by total gross profit; ties share a rank and can
cause skipped rank numbers. Total gross profit and margin % answer different
questions: a high-volume category can lead in dollars but not margin rate.
Useful for assortment, pricing, and supplier cost discussions.
*/
SELECT product_category,
       ROUND(SUM(gross_profit), 2) AS gross_profit,
       ROUND(100 * SUM(gross_profit) / SUM(net_sales), 2) AS margin_percent,
       RANK() OVER (ORDER BY SUM(gross_profit) DESC) AS profit_rank
FROM completed
GROUP BY product_category
ORDER BY profit_rank;

/*
===============================================================================
PROJECT CONCLUSION AND NEXT STEPS
===============================================================================
This script provides a reproducible framework for descriptive supermarket
analytics, a simple seasonal forecast, customer segmentation and inactivity
metrics, category affinity, and gross financial performance reporting.

Potential improvements:
1. Validate missing values, duplicate rows, and financial arithmetic.
2. Use distinct transaction baskets for purchase frequency.
3. Backtest forecasts and account for incomplete or missing months.
4. Add segment-level retention and cohort analysis.
5. Perform same-basket association analysis using a reliable basket key.
6. Use NULLIF(SUM(net_sales), 0) in margin denominators for robustness.
7. Visualize validated results with Power BI or Python.

No findings are asserted without executing against the source CSV.
===============================================================================
END OF SCRIPT
===============================================================================
*/
