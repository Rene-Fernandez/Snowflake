-- =====================================================================
-- 03_governance_demo.sql
-- Shows dynamic data masking and row access policies side by side.
--
-- Run as SVC_ADMIN (key-pair auth), which holds each persona role directly
-- (see terraform/governance.tf). Example, from the repository root:
--   set -a; . ./.env; set +a
--   snow sql --account "$SNOWFLAKE_ACCOUNT" --user "$SNOWFLAKE_ADMIN" \
--     --authenticator SNOWFLAKE_JWT --private-key-file "$SNOWFLAKE_PV_ADMIN_KEY_PATH" \
--     -f scripts/03_governance_demo.sql
--
-- Analysts only have USAGE on WH_ANALYTICS_L (Large, 60s auto-suspend), so the
-- analyst sections run on it; the cost of this script is a fraction of a credit.
-- =====================================================================

-- Secondary roles must be off. With them on, the session also holds every role
-- reachable from SVC_ADMIN's other roles (including the engineer), the policies'
-- IS_ROLE_IN_SESSION exemption fires, and every persona would see clear text.
USE SECONDARY ROLES NONE;

-- ---------------------------------------------------------------------
-- 1. Engineer: clear text, all rows (needed to build the marts)
-- ---------------------------------------------------------------------
USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
SELECT CUSTOMER_ID, EMAIL, PHONE_NUMBER, DATE_OF_BIRTH, NATIONAL_ID
FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS ORDER BY CUSTOMER_ID LIMIT 3;

-- ---------------------------------------------------------------------
-- 2. Analyst: same query, masked columns (tags propagated into GOLD)
-- ---------------------------------------------------------------------
USE ROLE RL_DATA_ANALYST;
USE WAREHOUSE WH_ANALYTICS_L;
SELECT CUSTOMER_ID, EMAIL, PHONE_NUMBER, DATE_OF_BIRTH, NATIONAL_ID
FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS ORDER BY CUSTOMER_ID LIMIT 3;

SELECT CARD_NUMBER, TRANSACTION_COUNTRY
FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS ORDER BY TRANSACTION_ID LIMIT 3;

-- The global analyst sees every country.
SELECT TRANSACTION_COUNTRY, COUNT(*) AS TXNS
FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS GROUP BY 1 ORDER BY 1;

-- ---------------------------------------------------------------------
-- 3. Regional analysts: masked columns AND only their countries
-- ---------------------------------------------------------------------
USE ROLE RL_ANALYST_NA;
SELECT TRANSACTION_COUNTRY, COUNT(*) AS TXNS
FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS GROUP BY 1 ORDER BY 1;

USE ROLE RL_ANALYST_EU;
SELECT TRANSACTION_COUNTRY, COUNT(*) AS TXNS
FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS GROUP BY 1 ORDER BY 1;

-- ---------------------------------------------------------------------
-- 4. Governance: lineage of tags and policy coverage (INFORMATION_SCHEMA)
-- ---------------------------------------------------------------------
USE ROLE RL_GOVERNANCE_ADMIN;
USE WAREHOUSE WH_SECURITY_XS;

-- Tags on the columns of a GOLD table (propagated from BRONZE)
SELECT COLUMN_NAME, TAG_NAME, TAG_VALUE, APPLY_METHOD
FROM TABLE(FINTECH_PROD.INFORMATION_SCHEMA.TAG_REFERENCES_ALL_COLUMNS('FINTECH_PROD.GOLD.DIM_CUSTOMERS', 'TABLE'))
ORDER BY COLUMN_NAME, TAG_NAME;

-- Masking and row access policies in effect on a GOLD table
SELECT POLICY_NAME, POLICY_KIND, REF_COLUMN_NAME
FROM TABLE(FINTECH_PROD.INFORMATION_SCHEMA.POLICY_REFERENCES(REF_ENTITY_NAME => 'FINTECH_PROD.GOLD.FCT_TRANSACTIONS', REF_ENTITY_DOMAIN => 'TABLE'))
ORDER BY POLICY_KIND, REF_COLUMN_NAME;
