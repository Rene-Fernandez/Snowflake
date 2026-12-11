-- =====================================================================
-- 00_preflight.sql   |   Run ONCE, 15 minutes before the talk.   |   Snowsight worksheet
-- Open as ACCOUNTADMIN. Nothing here changes data. The only change is in
-- CELL 0.1: it lets YOUR Snowsight user switch to the demo personas.
-- 90_reset.sql removes it.
-- =====================================================================

-- ▶ CELL 0.1  Let my own user switch to the demo roles (one time, undone by 90_reset.sql)
USE ROLE ACCOUNTADMIN;
SET me = CURRENT_USER();
GRANT ROLE RL_DATA_ENGINEER TO USER IDENTIFIER($me);
GRANT ROLE RL_DATA_ANALYST  TO USER IDENTIFIER($me);
GRANT ROLE RL_ANALYST_NA    TO USER IDENTIFIER($me);
GRANT ROLE RL_ANALYST_EU    TO USER IDENTIFIER($me);

-- ▶ CELL 0.2  Warehouses should be suspended (so the audience sees them resume) AND no resource monitor
--             may be over quota. If used_credits >= credit_quota, the warehouse will not resume.
SHOW WAREHOUSES;
SHOW RESOURCE MONITORS;

-- ▶ CELL 0.3  Are the AI functions allowed on this account today? (trial accounts can restrict them)
USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
SELECT AI_COMPLETE('llama3.1-70b', 'Reply with exactly one word: ready') AS ai_check;

-- ▶ CELL 0.4  The three AI objects the talk depends on
SHOW SEMANTIC VIEWS IN SCHEMA FINTECH_PROD.GOLD;
-- indexing_state and serving_state must both be ACTIVE:
SHOW CORTEX SEARCH SERVICES IN SCHEMA FINTECH_PROD.GOLD;
SHOW STREAMLITS IN SCHEMA FINTECH_PROD.GOLD;

-- ▶ CELL 0.5  The PDF is on the stage and chunked (expect 1 file, 17 chunks)
SELECT relative_path, size FROM DIRECTORY(@FINTECH_PROD.GOLD.POLICY_DOCS_STAGE);
SELECT COUNT(*) AS chunks FROM FINTECH_PROD.GOLD.POLICY_CHUNKS;

-- ▶ CELL 0.6  Data is there (expect 100,000 transactions)
SELECT COUNT(*) AS transactions FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS;
