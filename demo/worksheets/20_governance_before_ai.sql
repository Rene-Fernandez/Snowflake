-- =====================================================================
-- 20_governance_before_ai.sql   |   3 min   |   Snowsight worksheet
-- Point: the AI layer sits on the same tagged, masked tables. Same SQL, different role.
-- Needs CELL 0.1 of 00_preflight.sql.
-- =====================================================================

-- Snowsight turns secondary roles ON by default. If you skip this line the engineer role
-- leaks into the analyst session and everyone sees clear text.
USE SECONDARY ROLES NONE;

-- ▶ CELL 2.1  Engineer: clear text (dbt needs it to build the marts)
USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
SELECT customer_id, email, national_id FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS ORDER BY customer_id LIMIT 3;

-- ▶ CELL 2.2  Analyst: the SAME statement, masked. The tag PII_TYPE drives the policy, it followed the data into GOLD.
USE ROLE RL_DATA_ANALYST;
USE WAREHOUSE WH_ANALYTICS_L;
SELECT customer_id, email, national_id FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS ORDER BY customer_id LIMIT 3;

-- ▶ CELL 2.3  Regional analyst: masked AND only North America rows
USE ROLE RL_ANALYST_NA;
SELECT transaction_country, COUNT(*) AS txns FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS GROUP BY 1 ORDER BY 1;

-- ▶ CELL 2.4  Back to the engineer for the rest of the talk
USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
