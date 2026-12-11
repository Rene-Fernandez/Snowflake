-- =====================================================================
-- 01_predemo_reset_and_check.sql   |   Run before EVERY dry run and again right before you go on stage
-- Snowsight worksheet. Safe to run as many times as you like (idempotent).
--
-- What it does, in order:
--   1.1  gives YOUR user the demo roles (idempotent)
--   1.2  cleans up anything a previous run left behind and puts the demo in its start state
--   1.3  one scoreboard of PASS / FAIL checks (the cell you read before going on)
--   1.4  persona smoke test: masking and row access really work for your user
--   1.5  lists leftovers it will NOT delete for you
--   1.6  leaves the warehouses cold, so the audience sees them resume
--
-- GO means: every row in 1.3 is PASS (WARN is fine), and both rows of 1.4 say PASS.
-- Run each cell on its own: put the cursor in the cell and use "Run all" only for 1.3 (it is a single statement).
-- =====================================================================

-- ▶ CELL 1.1  Demo roles for my own Snowsight user (needs ACCOUNTADMIN; 90_reset.sql removes them)
USE SECONDARY ROLES NONE;
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE WH_SECURITY_XS;
SET me = CURRENT_USER();
GRANT ROLE RL_DATA_ENGINEER TO USER IDENTIFIER($me);
GRANT ROLE RL_DATA_ANALYST  TO USER IDENTIFIER($me);
GRANT ROLE RL_ANALYST_NA    TO USER IDENTIFIER($me);
GRANT ROLE RL_ANALYST_EU    TO USER IDENTIFIER($me);

-- ▶ CELL 1.2  Clean up and reset to the start state
--             Only things THIS demo creates or changes. It never drops a table, schema or database.
-- Session variables from the lab cells
UNSET model;
-- Temporary tables of the RAG lab (they vanish with the session anyway)
DROP TABLE IF EXISTS FINTECH_PROD.GOLD.DEMO_POLICY_TEXT;
-- The dbt schedule must be OFF (children first, then the root). It stays off on purpose.
ALTER TASK IF EXISTS FINTECH_PROD.OPS.TASK_DBT_TEST SUSPEND;
ALTER TASK IF EXISTS FINTECH_PROD.OPS.TASK_DBT_RUN  SUSPEND;
-- Scratch objects left by earlier tests, if any
DROP WAREHOUSE IF EXISTS LAB_TMP_WH;
DROP ROLE IF EXISTS LAB_TMP_ROLE;
DROP TABLE IF EXISTS FINTECH_DEV.OPS.LAB_TMP_T;

-- ▶ CELL 1.3  THE SCOREBOARD. One statement, about 20 seconds. Everything must be PASS (WARN is acceptable).
--             Thresholds are in the VALUES lists below: edit them if you plan a longer session.
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE WH_SECURITY_XS;
EXECUTE IMMEDIATE $$
DECLARE
  res RESULTSET;
  n NUMBER;
BEGIN
  CREATE OR REPLACE TEMPORARY TABLE FINTECH_PROD.OPS.PREDEMO_CHECKS (seq NUMBER, check_name STRING, status STRING, detail STRING);

  -- 1. Resource monitors: enough credits left, otherwise the warehouse will not resume
  SHOW RESOURCE MONITORS;
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS
  SELECT 10, 'Credits left on ' || t.monitor_name,
         IFF((r."credit_quota"::FLOAT - r."used_credits"::FLOAT) >= t.min_credits, 'PASS', 'FAIL'),
         ROUND(r."credit_quota"::FLOAT - r."used_credits"::FLOAT, 2) || ' left, need at least ' || t.min_credits
  FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())) r
  JOIN (SELECT * FROM VALUES ('RM_ACCOUNT', 8), ('RM_WH_ANALYTICS_L', 4), ('RM_WH_DBT_M', 2),
                             ('RM_WH_SECURITY_XS', 0.5), ('RM_WH_INGESTION_XS', 0.2) AS v(monitor_name, min_credits)) t
    ON r."name" = t.monitor_name;

  -- 2. AI functions work today (a trial account can restrict them)
  BEGIN
    LET ans STRING := (SELECT AI_COMPLETE('llama3.1-70b', 'Reply with one word: ok'));
    INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 20, 'AI_COMPLETE works', 'PASS', LEFT(:ans, 40);
  EXCEPTION WHEN OTHER THEN
    INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 20, 'AI_COMPLETE works', 'FAIL', LEFT(:sqlerrm, 120);
  END;

  -- 3. Cortex Search service is built and serving
  DESCRIBE CORTEX SEARCH SERVICE FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE;
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS
  SELECT 30, 'Search service ACTIVE', IFF("indexing_state" = 'ACTIVE' AND "serving_state" = 'ACTIVE', 'PASS', 'FAIL'),
         'indexing=' || "indexing_state" || ' serving=' || "serving_state"
  FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

  -- 4. ...and it finds the step-up clause for the demo question (retrieval, no LLM)
  BEGIN
    n := (SELECT COUNT(*) FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
            'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
            '{"query": "is step-up authentication required for a 7,000 dollar payment", "columns": ["chunk_id", "chunk_text"], "limit": 3}'
          ))['results'])) r WHERE r.value:chunk_text::STRING ILIKE '%step-up%');
    INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 40, 'Search finds the step-up clause', IFF(:n >= 1, 'PASS', 'FAIL'), :n || ' of 3 hits mention step-up';
  EXCEPTION WHEN OTHER THEN
    INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 40, 'Search finds the step-up clause', 'FAIL', LEFT(:sqlerrm, 120);
  END;

  -- 5. The document and its chunks
  n := (SELECT COUNT(*) FROM DIRECTORY(@FINTECH_PROD.GOLD.POLICY_DOCS_STAGE));
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 50, 'PDF on the stage', IFF(:n = 1, 'PASS', 'FAIL'), :n || ' file(s), expected 1';
  n := (SELECT COUNT(*) FROM FINTECH_PROD.GOLD.POLICY_CHUNKS);
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 60, 'Policy chunks', IFF(:n = 17, 'PASS', 'WARN'),
         :n || ' chunks, the script says 17 (if different, update the talk, or run make rag-setup)';

  -- 6. Data volume and the numbers quoted in the talk
  n := (SELECT COUNT(*) FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS);
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 70, 'Transactions', IFF(:n = 100000, 'PASS', 'WARN'), :n || ' rows, expected 100,000';
  n := (SELECT COUNT_IF(is_elevated_risk) FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS WHERE customer_segment = 'MASS_MARKET');
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 80, 'Elevated risk, MASS_MARKET (talk says 2,508)', IFF(:n = 2508, 'PASS', 'WARN'), :n || ' found';
  n := (SELECT COUNT(*) FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS WHERE customer_segment = 'MASS_MARKET' AND risk_rating = 'HIGH');
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 90, 'HIGH-only, MASS_MARKET (talk says 2,171)', IFF(:n = 2171, 'PASS', 'WARN'), :n || ' found';

  -- 7. The semantic view answers
  BEGIN
    n := (SELECT COUNT(*) FROM SEMANTIC_VIEW(FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS
            DIMENSIONS customers.customer_segment METRICS customers.elevated_risk_count));
    INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 100, 'Semantic view answers', IFF(:n = 4, 'PASS', 'FAIL'), :n || ' segments, expected 4';
  EXCEPTION WHEN OTHER THEN
    INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 100, 'Semantic view answers', 'FAIL', LEFT(:sqlerrm, 120);
  END;

  -- 8. Streamlit app and its files
  SHOW STREAMLITS IN SCHEMA FINTECH_PROD.GOLD;
  n := (SELECT COUNT(*) FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 110, 'Streamlit app exists', IFF(:n >= 1, 'PASS', 'FAIL'), :n || ' app(s)';
  LIST @FINTECH_PROD.GOLD.STREAMLIT_STAGE;
  n := (SELECT COUNT(*) FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())) WHERE "name" ILIKE '%fraud_detection_app.py');
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 120, 'App code on its stage', IFF(:n >= 1, 'PASS', 'FAIL'), :n || ' file(s) named fraud_detection_app.py';

  -- 9. dbt: project exists and the schedule is OFF
  SHOW DBT PROJECTS IN SCHEMA FINTECH_PROD.OPS;
  n := (SELECT COUNT(*) FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 130, 'dbt project object', IFF(:n >= 1, 'PASS', 'FAIL'), :n || ' project(s)';
  SHOW TASKS IN SCHEMA FINTECH_PROD.OPS;
  n := (SELECT COUNT(*) FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())) WHERE "state" <> 'suspended');
  INSERT INTO FINTECH_PROD.OPS.PREDEMO_CHECKS SELECT 140, 'dbt task schedule is off', IFF(:n = 0, 'PASS', 'FAIL'), :n || ' task(s) not suspended';

  res := (SELECT check_name, status, detail FROM FINTECH_PROD.OPS.PREDEMO_CHECKS ORDER BY seq, check_name);
  RETURN TABLE(res);
END;
$$;

-- ▶ CELL 1.4  Persona smoke test. Each row must say PASS. If USE ROLE fails: run CELL 1.1 as ACCOUNTADMIN.
USE SECONDARY ROLES NONE;
USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
SET eng_email = (SELECT email FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS ORDER BY customer_id LIMIT 1);

USE ROLE RL_DATA_ANALYST;
USE WAREHOUSE WH_ANALYTICS_L;
SELECT IFF(email <> $eng_email, 'PASS: analyst sees masked email', 'FAIL: analyst sees clear text, check secondary roles') AS result
FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS ORDER BY customer_id LIMIT 1;

USE ROLE RL_ANALYST_NA;
SELECT IFF(COUNT(DISTINCT transaction_country) = 3, 'PASS: North America analyst sees 3 countries',
           'FAIL: North America analyst sees ' || COUNT(DISTINCT transaction_country) || ' countries') AS result
FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS;

USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;

-- ▶ CELL 1.5  Leftovers this sheet does NOT delete. Normally every list is empty.
--             A clone database from the resilience demo, if you ever ran it:
SHOW DATABASES LIKE 'FINTECH_CLONE%';
-- Uncomment only if the list above is not empty and you are sure it is the throwaway clone:
-- DROP DATABASE IF EXISTS FINTECH_CLONE_DEMO;

-- ▶ CELL 1.6  LAST STEP: leave the warehouses cold so the audience sees them resume.
--             The first query in each segment then waits a few seconds for the warehouse. Say so out loud.
USE ROLE ACCOUNTADMIN;
EXECUTE IMMEDIATE $$
DECLARE
  whs ARRAY := ARRAY_CONSTRUCT('WH_ANALYTICS_L', 'WH_DBT_M', 'WH_INGESTION_XS', 'WH_SECURITY_XS');
BEGIN
  FOR i IN 0 TO 3 DO
    LET stmt STRING := 'ALTER WAREHOUSE ' || whs[i]::STRING || ' SUSPEND';
    BEGIN
      EXECUTE IMMEDIATE :stmt;
    EXCEPTION WHEN OTHER THEN
      NULL;   -- already suspended
    END;
  END FOR;
  RETURN 'warehouses suspended';
END;
$$;
USE ROLE RL_DATA_ENGINEER;
