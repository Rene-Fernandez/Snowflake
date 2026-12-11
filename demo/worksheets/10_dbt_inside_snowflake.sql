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

-- ▶ CELL 1.4  The task graph as data: who depends on whom. Predecessors column = the arrows of the DAG.
SELECT name, predecessors, state, schedule
FROM TABLE(FINTECH_PROD.INFORMATION_SCHEMA.TASK_DEPENDENTS(TASK_NAME => 'FINTECH_PROD.OPS.TASK_DBT_RUN', RECURSIVE => TRUE));

-- ▶ CELL 1.5  OPTIONAL: run the pipeline now (about 25 seconds, rebuilds the 6 models). Rehearse first.
--             Uncomment the next line to run it. Only TASK_DBT_RUN runs: the child task TASK_DBT_TEST is
--             suspended, and EXECUTE TASK skips suspended tasks. Tests are run directly in cell 1.8.
-- EXECUTE TASK FINTECH_PROD.OPS.TASK_DBT_RUN;

-- ▶ CELL 1.6  Watch it run. Rerun this every few seconds after the EXECUTE TASK in 1.5.
--             State goes SCHEDULED, EXECUTING, SUCCEEDED. Newest first.
SELECT name, state, scheduled_time, completed_time,
       DATEDIFF('second', query_start_time, completed_time) AS seconds,
       error_message
FROM TABLE(FINTECH_PROD.INFORMATION_SCHEMA.TASK_HISTORY(RESULT_LIMIT => 20))
WHERE name LIKE 'TASK_DBT%'
ORDER BY scheduled_time DESC
LIMIT 5;

-- ▶ CELL 1.7  What dbt itself did: the same execution history you get from dbt, as a table...
SELECT query_start_time, command, args, state, warehouse, dbt_version, error_message
FROM TABLE(FINTECH_PROD.INFORMATION_SCHEMA.DBT_PROJECT_EXECUTION_HISTORY())
ORDER BY query_start_time DESC
LIMIT 5;

--             ...and the per-model (or per-test) lines of the latest execution's log, what `dbt run` prints on a laptop.
--             Run this BEFORE cell 1.8, or it shows the test log instead of the run log.
SET qid = (SELECT query_id FROM TABLE(FINTECH_PROD.INFORMATION_SCHEMA.DBT_PROJECT_EXECUTION_HISTORY())
           ORDER BY query_start_time DESC LIMIT 1);
SELECT REGEXP_REPLACE(value, '\\x1b\\[[0-9;]*m', '') AS dbt_log
FROM TABLE(SPLIT_TO_TABLE(SYSTEM$GET_DBT_LOG($qid), CHR(10)))
WHERE value LIKE '%[info %'
  AND (value ILIKE '%OK created%' OR value ILIKE '% PASS %' OR value ILIKE '%Finished running%' OR value ILIKE '%Completed successfully%');

-- ▶ CELL 1.8  Run the 24 tests directly (about 20 seconds, read-only). Expect "Finished running 24 data tests".
--             The result column holds the dbt log, ending with PASS=24.
EXECUTE DBT PROJECT FINTECH_PROD.OPS.FINTECH_DBT ARGS = 'test --target prod';

-- ▶ CELL 1.9 Proof the marts were rebuilt: last_altered per model (staging views in SILVER, tables in GOLD)
SELECT table_schema, table_name, table_type, last_altered
FROM FINTECH_PROD.INFORMATION_SCHEMA.TABLES
WHERE (table_schema = 'SILVER' AND table_name IN ('STG_CUSTOMERS', 'STG_TRANSACTIONS'))
   OR (table_schema = 'GOLD'   AND table_name IN ('DIM_CUSTOMERS', 'FCT_TRANSACTIONS', 'AGG_CUSTOMER_RISK_SUMMARY', 'AGG_DAILY_CATEGORY_SPEND'))
ORDER BY last_altered;

-- ▶ CELL 1.10 THE DAG, from Snowflake's own lineage (equivalent of dbt docs' lineage graph). Edges upstream of DIM_CUSTOMERS,
--             up to 3 hops. The details column even records which task and query built it.
SELECT source_object_schema || '.' || source_object_name AS source_object,
       target_object_schema || '.' || target_object_name AS target_object,
       distance,
       PARSE_JSON(process):task.name::STRING AS built_by_task
FROM TABLE(SNOWFLAKE.CORE.GET_LINEAGE('FINTECH_PROD.GOLD.DIM_CUSTOMERS', 'TABLE', 'UPSTREAM', 3))
ORDER BY distance, source_object;
-- In Snowsight, the same graph is drawn for you: Catalog > Database Explorer > FINTECH_PROD > GOLD > DIM_CUSTOMERS > Lineage tab.

-- ▶ CELL 1.11  The business rule that matters later. It lives ONLY here, in the dbt model (open
--             dbt_project/models/marts/dim_customers.sql in the Workspace). Output of the rule:
SELECT customer_segment,
       COUNT_IF(is_elevated_risk) AS elevated_risk_customers
FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS
GROUP BY 1 ORDER BY 2 DESC;

