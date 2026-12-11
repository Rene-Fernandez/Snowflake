-- =====================================================================
-- 90_reset.sql   |   after the talk   |   Snowsight worksheet
-- The worksheets create only TEMPORARY tables (gone with the session). The one real change is the
-- role grants from CELL 0.1. This removes them.
-- =====================================================================
USE ROLE ACCOUNTADMIN;
SET me = CURRENT_USER();
REVOKE ROLE RL_DATA_ENGINEER FROM USER IDENTIFIER($me);
REVOKE ROLE RL_DATA_ANALYST  FROM USER IDENTIFIER($me);
REVOKE ROLE RL_ANALYST_NA    FROM USER IDENTIFIER($me);
REVOKE ROLE RL_ANALYST_EU    FROM USER IDENTIFIER($me);

-- Optional: pause the warehouses so nothing keeps running
-- ALTER WAREHOUSE WH_ANALYTICS_L SUSPEND;
