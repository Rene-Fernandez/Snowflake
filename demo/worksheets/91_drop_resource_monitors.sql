-- =====================================================================
-- 91  DROP the resource monitors for the demo (keep in its own tab)
-- Role: ACCOUNTADMIN (resource monitors can only be managed by it).
-- Undo: run 92_recreate_resource_monitors.sql.
-- Dropping a monitor also removes its warehouse / account assignment.
-- Warehouses keep running and are no longer capped, so re-create them
-- after the demo. Cells are run one at a time with Cmd+Enter.
-- =====================================================================
USE ROLE ACCOUNTADMIN;
USE SECONDARY ROLES NONE;

-- CELL 1  What exists now (keep this output as the "before" picture)
SHOW RESOURCE MONITORS;

-- CELL 2  Take the account-level monitor off, then drop all five
ALTER ACCOUNT UNSET RESOURCE_MONITOR;
DROP RESOURCE MONITOR IF EXISTS RM_ACCOUNT;
DROP RESOURCE MONITOR IF EXISTS RM_WH_DBT_M;
DROP RESOURCE MONITOR IF EXISTS RM_WH_ANALYTICS_L;
DROP RESOURCE MONITOR IF EXISTS RM_WH_INGESTION_XS;
DROP RESOURCE MONITOR IF EXISTS RM_WH_SECURITY_XS;

-- CELL 3  Check: no monitors left, no warehouse points at one
SHOW RESOURCE MONITORS;
SHOW WAREHOUSES;
SELECT "name" AS WAREHOUSE, "state" AS STATE, "resource_monitor" AS MONITOR
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
ORDER BY 1;

-- CELL 4  If a warehouse was already blocked, resume it
ALTER WAREHOUSE WH_ANALYTICS_L RESUME IF SUSPENDED;
