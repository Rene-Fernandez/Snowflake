-- =====================================================================
-- 30_semantic_layer.sql   |   6 min   |   Snowsight worksheet
-- Point: business meaning is defined once, in a semantic view, and both SQL and
-- Cortex Analyst use it. The semantic view carries the rule that lives in dbt.
-- Open scripts/07_cortex_semantic_setup.sql in the Workspace to show the YAML.
-- =====================================================================
USE SECONDARY ROLES NONE;
USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;

-- ▶ CELL 3.1  What is inside the semantic view: dimensions, metrics, facts (no PII columns)
SHOW SEMANTIC DIMENSIONS IN FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS;
SHOW SEMANTIC METRICS    IN FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS;

-- ▶ CELL 3.2  Ask for a governed metric with plain SQL. No join, no filter, no CASE written by the caller.
SELECT * FROM SEMANTIC_VIEW(
  FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS
  DIMENSIONS transactions.merchant_category
  METRICS    transactions.fraud_rate, transactions.total_volume
) ORDER BY fraud_rate DESC;

-- ▶ CELL 3.3  THE TRAP. "Elevated risk customers by segment", written by someone who has not read the dbt model:
SELECT customer_segment, COUNT(*) AS naive_high_only
FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS
WHERE risk_rating = 'HIGH'
GROUP BY 1 ORDER BY 2 DESC;

-- ▶ CELL 3.4  The same question through the semantic view. The compound rule (HIGH or any fraud-flagged
--             transaction) is part of the metric definition, so every consumer gets the same number.
SELECT * FROM SEMANTIC_VIEW(
  FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS
  DIMENSIONS customers.customer_segment
  METRICS    customers.elevated_risk_count, customers.customer_count
) ORDER BY elevated_risk_count DESC;

-- ▶ CELL 3.5  UI part, no SQL: AI & ML > Cortex Analyst (or Snowflake Intelligence), pick
--             FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS and ask the three questions in the script.
--             Then click "SQL" on the answer: it is the same SEMANTIC_VIEW query as above.
