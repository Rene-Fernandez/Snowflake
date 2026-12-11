-- =====================================================================
-- 60_streamlit_under_the_hood.sql   |   4 min   |   Snowsight worksheet
-- Point: the app is not a separate system. It runs the same SQL you just ran, as one owner role.
-- Open the app first (Projects > Streamlit > Fraud Detection & Risk Investigation), click a row and press
-- "Explain with AI", then come back here.
-- =====================================================================
USE SECONDARY ROLES NONE;
-- ACCOUNTADMIN only to read the app role's query history
USE ROLE ACCOUNTADMIN;
USE WAREHOUSE WH_SECURITY_XS;

-- ▶ CELL 6.1  The app is an object in the schema, its code is files on a stage
SHOW STREAMLITS IN SCHEMA FINTECH_PROD.GOLD;
LIST @FINTECH_PROD.GOLD.STREAMLIT_STAGE;

-- ▶ CELL 6.2  Who does the app run as, and what may that role do? (a masked-only owner, not an engineer)
SHOW GRANTS TO ROLE RL_STREAMLIT_APP;

-- ▶ CELL 6.3  Proof the app is just SQL: the statements it sent in the last hour, as RL_STREAMLIT_APP
SELECT start_time, role_name, warehouse_name,
       LEFT(REGEXP_REPLACE(query_text, '\\s+', ' '), 110) AS query_text
FROM TABLE(FINTECH_PROD.INFORMATION_SCHEMA.QUERY_HISTORY(
       END_TIME_RANGE_START => DATEADD('hour', -1, CURRENT_TIMESTAMP()), RESULT_LIMIT => 1000))
WHERE role_name = 'RL_STREAMLIT_APP'
  AND (query_text ILIKE '%SEARCH_PREVIEW%' OR query_text ILIKE '%AI_COMPLETE%')
ORDER BY start_time DESC
LIMIT 10;

-- ▶ CELL 6.4  The owner's-rights limit, shown instead of told: what the app role sees is the same for every viewer.
USE ROLE RL_STREAMLIT_APP;
USE WAREHOUSE WH_ANALYTICS_L;
SELECT card_number, transaction_country FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS ORDER BY transaction_id LIMIT 3;

USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
