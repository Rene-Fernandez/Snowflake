-- =====================================================================
-- 05_resilience_demo.sql
-- Time Travel, UNDROP and zero-copy table cloning, on throwaway tables in
-- FINTECH_PROD.OPS (7-day Time Travel). Production tables are only READ.
--
-- Run as SVC_DBT_EXEC (role RL_DATA_ENGINEER), from the repository root:
--       snow sql -c fintech_dbt -f scripts/05_resilience_demo.sql
-- Cleans up after itself. Database/schema level demos: 05b_database_clone_demo.sql
-- =====================================================================

USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
USE SCHEMA FINTECH_PROD.OPS;

-- ---------------------------------------------------------------------
-- 1. Time Travel: break a table, then look at it before the damage
--    (non-PII columns only)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE TT_DEMO AS
  SELECT CUSTOMER_ID, CUSTOMER_SEGMENT, RISK_RATING, CREDIT_SCORE
  FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS
  LIMIT 1000;

SET t_before = (SELECT CURRENT_TIMESTAMP()::STRING);
CALL SYSTEM$WAIT(3);

-- Accidental damage 1: wrongly delete a whole risk class
DELETE FROM TT_DEMO WHERE RISK_RATING = 'HIGH';
SET delete_query = (SELECT LAST_QUERY_ID());

-- Accidental damage 2: wrongly overwrite scores
UPDATE TT_DEMO SET CREDIT_SCORE = 0 WHERE CUSTOMER_SEGMENT = 'PREMIUM';

SELECT 'now'                          AS VIEW_AT, COUNT(*) AS ROW_COUNT, SUM(IFF(CREDIT_SCORE = 0, 1, 0)) AS ZERO_SCORES FROM TT_DEMO
UNION ALL
SELECT 'at timestamp (before damage)', COUNT(*), SUM(IFF(CREDIT_SCORE = 0, 1, 0))
  FROM TT_DEMO AT (TIMESTAMP => $t_before::TIMESTAMP_LTZ)
UNION ALL
SELECT 'before the DELETE statement', COUNT(*), SUM(IFF(CREDIT_SCORE = 0, 1, 0))
  FROM TT_DEMO BEFORE (STATEMENT => $delete_query);

-- Restore the pre-damage state with a zero-copy clone from Time Travel
CREATE OR REPLACE TABLE TT_DEMO_RESTORED CLONE TT_DEMO AT (TIMESTAMP => $t_before::TIMESTAMP_LTZ);
SELECT 'restored clone' AS TABLE_NAME, COUNT(*) AS ROW_COUNT FROM TT_DEMO_RESTORED;

-- ---------------------------------------------------------------------
-- 2. UNDROP: drop a table, prove it is gone, bring it back
-- ---------------------------------------------------------------------
DROP TABLE TT_DEMO;
SELECT COUNT(*) AS TT_DEMO_VISIBLE_AFTER_DROP FROM FINTECH_PROD.INFORMATION_SCHEMA.TABLES
  WHERE TABLE_SCHEMA = 'OPS' AND TABLE_NAME = 'TT_DEMO';

UNDROP TABLE TT_DEMO;
SELECT 'after UNDROP' AS STATE, COUNT(*) AS ROW_COUNT FROM TT_DEMO;

-- ---------------------------------------------------------------------
-- 3. Zero-copy clone of a real, larger table (100k rows, read-only on PROD)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE FCT_CLONE_DEMO CLONE FINTECH_PROD.GOLD.FCT_TRANSACTIONS;

-- Storage right after cloning: both tables share one CLONE_GROUP_ID and the
-- clone owns almost no bytes of its own.
SELECT TABLE_NAME, CLONE_GROUP_ID, ACTIVE_BYTES, RETAINED_FOR_CLONE_BYTES
FROM FINTECH_PROD.INFORMATION_SCHEMA.TABLE_STORAGE_METRICS
WHERE TABLE_CATALOG = 'FINTECH_PROD'
  AND ((TABLE_SCHEMA = 'GOLD' AND TABLE_NAME = 'FCT_TRANSACTIONS')
    OR (TABLE_SCHEMA = 'OPS'  AND TABLE_NAME = 'FCT_CLONE_DEMO'))
ORDER BY TABLE_NAME;

-- Change part of the clone: only the touched micro-partitions diverge.
UPDATE FCT_CLONE_DEMO SET AMOUNT = AMOUNT * 2 WHERE TRANSACTION_COUNTRY = 'JP';

SELECT TABLE_NAME, CLONE_GROUP_ID, ACTIVE_BYTES, RETAINED_FOR_CLONE_BYTES
FROM FINTECH_PROD.INFORMATION_SCHEMA.TABLE_STORAGE_METRICS
WHERE TABLE_CATALOG = 'FINTECH_PROD'
  AND ((TABLE_SCHEMA = 'GOLD' AND TABLE_NAME = 'FCT_TRANSACTIONS')
    OR (TABLE_SCHEMA = 'OPS'  AND TABLE_NAME = 'FCT_CLONE_DEMO'))
ORDER BY TABLE_NAME;

-- The source is untouched by changes to the clone.
SELECT 'source' AS TABLE_NAME, SUM(AMOUNT) AS JP_AMOUNT FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS WHERE TRANSACTION_COUNTRY = 'JP'
UNION ALL
SELECT 'clone', SUM(AMOUNT) FROM FCT_CLONE_DEMO WHERE TRANSACTION_COUNTRY = 'JP';

-- ---------------------------------------------------------------------
-- Cleanup
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS TT_DEMO;
DROP TABLE IF EXISTS TT_DEMO_RESTORED;
DROP TABLE IF EXISTS FCT_CLONE_DEMO;
