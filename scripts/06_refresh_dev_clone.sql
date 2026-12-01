-- =====================================================================
-- 06_refresh_dev_clone.sql
-- Refresh FINTECH_DEV from FINTECH_PROD with zero-copy table clones.
--
-- FINTECH_DEV is created and owned by Terraform (database, schemas, managed
-- access, grants incl. future grants). A database-level
-- CREATE OR REPLACE DATABASE ... CLONE would drop it and break that state, so
-- the data is refreshed table by table instead: no storage is copied, and the
-- future grants on the DEV schemas apply to every clone automatically.
--
-- Views are not cloned: the dbt views in SILVER reference FINTECH_PROD by full
-- name, so a cloned view would still read production. Run dbt against DEV to
-- rebuild them.
--
-- Run as SVC_DBT_EXEC (role RL_DATA_ENGINEER), from the repository root:
--       snow sql -c fintech_dbt -f scripts/06_refresh_dev_clone.sql
-- Re-running replaces the DEV tables with fresh clones of PROD.
-- =====================================================================

USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;

EXECUTE IMMEDIATE $$
DECLARE
  tables CURSOR FOR
    SELECT TABLE_SCHEMA, TABLE_NAME
    FROM FINTECH_PROD.INFORMATION_SCHEMA.TABLES
    WHERE TABLE_TYPE = 'BASE TABLE'
      AND TABLE_SCHEMA IN ('BRONZE', 'GOLD')
    ORDER BY TABLE_SCHEMA, TABLE_NAME;
  cloned INTEGER DEFAULT 0;
BEGIN
  FOR t IN tables DO
    EXECUTE IMMEDIATE
      'CREATE OR REPLACE TABLE FINTECH_DEV.' || t.TABLE_SCHEMA || '.' || t.TABLE_NAME ||
      ' CLONE FINTECH_PROD.' || t.TABLE_SCHEMA || '.' || t.TABLE_NAME;
    cloned := cloned + 1;
  END FOR;
  RETURN 'Cloned ' || cloned || ' tables from FINTECH_PROD into FINTECH_DEV';
END;
$$;

-- Verify: same row counts as production
SELECT 'PROD' AS DB, (SELECT COUNT(*) FROM FINTECH_PROD.BRONZE.CUSTOMERS_RAW) AS CUSTOMERS,
       (SELECT COUNT(*) FROM FINTECH_PROD.BRONZE.TRANSACTIONS_RAW) AS TRANSACTIONS,
       (SELECT COUNT(*) FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS) AS FCT_TRANSACTIONS
UNION ALL
SELECT 'DEV', (SELECT COUNT(*) FROM FINTECH_DEV.BRONZE.CUSTOMERS_RAW),
       (SELECT COUNT(*) FROM FINTECH_DEV.BRONZE.TRANSACTIONS_RAW),
       (SELECT COUNT(*) FROM FINTECH_DEV.GOLD.FCT_TRANSACTIONS);
