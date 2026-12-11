-- =====================================================================
-- 10_dbt_inside_snowflake.sql   |   4 min, "tell and show"   |   Snowsight worksheet
-- Nothing here changes data unless you choose the optional CELL 1.5.
-- =====================================================================
USE SECONDARY ROLES NONE;
USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;

-- ▶ CELL 1.1  The dbt project is a Snowflake object, deployed from Git
SHOW DBT PROJECTS IN SCHEMA FINTECH_PROD.OPS;

-- ▶ CELL 1.2  The scheduler is a task graph: run, then test AFTER it. Schedule is defined but suspended.
SHOW TASKS IN SCHEMA FINTECH_PROD.OPS;

-- ▶ CELL 1.3  The recent executions of the graph (no dbt on a laptop, no CI server).
--             INFORMATION_SCHEMA only keeps 7 days, so ACCOUNT_USAGE is used (lag up to about 45 minutes).
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE WH_SECURITY_XS;
SELECT name, state, scheduled_time, completed_time,
       DATEDIFF('second', query_start_time, completed_time) AS seconds
FROM SNOWFLAKE.ACCOUNT_USAGE.TASK_HISTORY
WHERE database_name = 'FINTECH_PROD' AND name IN ('TASK_DBT_RUN', 'TASK_DBT_TEST')
ORDER BY scheduled_time DESC
LIMIT 10;
USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;

-- ▶ CELL 1.4  The business rule that matters later. It lives ONLY here, in the dbt model (open
--             dbt_project/models/marts/dim_customers.sql in the Workspace). Output of the rule:
SELECT customer_segment,
       COUNT_IF(is_elevated_risk) AS elevated_risk_customers
FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS
GROUP BY 1 ORDER BY 2 DESC;

-- ▶ CELL 1.5  OPTIONAL, runs the whole graph (about 1 to 2 minutes, rebuilds the marts). Rehearse first.
-- EXECUTE TASK FINTECH_PROD.OPS.TASK_DBT_RUN;
