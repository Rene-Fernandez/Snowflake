-- =====================================================================
-- 01_ingest_raw_data.sql
-- Load the mock Fintech CSVs into the BRONZE layer.
--
-- Prerequisites:
--   * Terraform foundation applied (roles, warehouses, databases, schemas)
--   * data/raw/customers.csv and data/raw/transactions.csv generated with
--       python scripts/generate_mock_data.py
--
-- PUT is a client-side command: run this script with SnowSQL or the
-- Snowflake CLI from the REPOSITORY ROOT, e.g.
--       snow sql -f scripts/01_ingest_raw_data.sql
-- (Snowsight worksheets cannot execute PUT.) Authenticate as SVC_DBT_EXEC
-- or RENE_ADMIN using key-pair auth, never a password.
-- =====================================================================

USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_INGESTION_XS;
USE DATABASE FINTECH_PROD;
USE SCHEMA BRONZE;

-- ---------------------------------------------------------------------
-- 1. File format and internal stage
-- ---------------------------------------------------------------------
CREATE FILE FORMAT IF NOT EXISTS BRONZE.CSV_RAW_FORMAT
  TYPE                         = CSV
  FIELD_DELIMITER              = ','
  SKIP_HEADER                  = 1
  FIELD_OPTIONALLY_ENCLOSED_BY = '"'
  NULL_IF                      = ('', 'NULL')
  EMPTY_FIELD_AS_NULL          = TRUE
  TRIM_SPACE                   = TRUE
  COMMENT = 'CSV format for raw mock data files.';

CREATE STAGE IF NOT EXISTS BRONZE.RAW_DATA_STAGE
  FILE_FORMAT = BRONZE.CSV_RAW_FORMAT
  COMMENT     = 'Internal stage for raw mock data files.';

-- ---------------------------------------------------------------------
-- 2. Bronze tables
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS BRONZE.CUSTOMERS_RAW (
  CUSTOMER_ID       VARCHAR        NOT NULL,
  FIRST_NAME        VARCHAR,
  LAST_NAME         VARCHAR,
  EMAIL             VARCHAR,
  PHONE_NUMBER      VARCHAR,
  DATE_OF_BIRTH     DATE,
  NATIONAL_ID       VARCHAR,
  ADDRESS_LINE      VARCHAR,
  CITY              VARCHAR,
  STATE             VARCHAR,
  POSTAL_CODE       VARCHAR,
  COUNTRY           VARCHAR,
  CUSTOMER_SEGMENT  VARCHAR,
  KYC_STATUS        VARCHAR,
  CREDIT_SCORE      NUMBER(3, 0),
  ANNUAL_INCOME     NUMBER(12, 2),
  RISK_RATING       VARCHAR,
  CREATED_AT        TIMESTAMP_NTZ,
  _SOURCE_FILE      VARCHAR,
  _SOURCE_ROW       NUMBER,
  _LOADED_AT        TIMESTAMP_NTZ  DEFAULT CURRENT_TIMESTAMP()
)
COMMENT = 'Raw customer profiles. Contains sensitive columns (EMAIL, PHONE_NUMBER, DATE_OF_BIRTH, NATIONAL_ID).';

CREATE TABLE IF NOT EXISTS BRONZE.TRANSACTIONS_RAW (
  TRANSACTION_ID    VARCHAR        NOT NULL,
  CUSTOMER_ID       VARCHAR        NOT NULL,
  CARD_NUMBER       VARCHAR,
  MERCHANT_NAME     VARCHAR,
  MERCHANT_CATEGORY VARCHAR,
  AMOUNT            NUMBER(12, 2),
  CURRENCY          VARCHAR,
  TRANSACTION_TS    TIMESTAMP_NTZ,
  CHANNEL           VARCHAR,
  STATUS            VARCHAR,
  COUNTRY           VARCHAR,
  IS_FRAUD          BOOLEAN,
  _SOURCE_FILE      VARCHAR,
  _SOURCE_ROW       NUMBER,
  _LOADED_AT        TIMESTAMP_NTZ  DEFAULT CURRENT_TIMESTAMP()
)
COMMENT = 'Raw card transactions. Contains sensitive column CARD_NUMBER.';

-- ---------------------------------------------------------------------
-- 3. Upload files to the stage (run from the repository root)
-- ---------------------------------------------------------------------
PUT file://data/raw/customers.csv    @BRONZE.RAW_DATA_STAGE/customers/    AUTO_COMPRESS = TRUE OVERWRITE = TRUE;
PUT file://data/raw/transactions.csv @BRONZE.RAW_DATA_STAGE/transactions/ AUTO_COMPRESS = TRUE OVERWRITE = TRUE;

LIST @BRONZE.RAW_DATA_STAGE;

-- ---------------------------------------------------------------------
-- 4. Load into Bronze (re-running skips files that were already loaded)
-- ---------------------------------------------------------------------
COPY INTO BRONZE.CUSTOMERS_RAW (
  CUSTOMER_ID, FIRST_NAME, LAST_NAME, EMAIL, PHONE_NUMBER, DATE_OF_BIRTH, NATIONAL_ID,
  ADDRESS_LINE, CITY, STATE, POSTAL_CODE, COUNTRY, CUSTOMER_SEGMENT, KYC_STATUS,
  CREDIT_SCORE, ANNUAL_INCOME, RISK_RATING, CREATED_AT, _SOURCE_FILE, _SOURCE_ROW
)
FROM (
  SELECT $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18,
         METADATA$FILENAME, METADATA$FILE_ROW_NUMBER
  FROM @BRONZE.RAW_DATA_STAGE/customers/
)
FILE_FORMAT = (FORMAT_NAME = 'BRONZE.CSV_RAW_FORMAT')
ON_ERROR    = 'ABORT_STATEMENT';

COPY INTO BRONZE.TRANSACTIONS_RAW (
  TRANSACTION_ID, CUSTOMER_ID, CARD_NUMBER, MERCHANT_NAME, MERCHANT_CATEGORY, AMOUNT,
  CURRENCY, TRANSACTION_TS, CHANNEL, STATUS, COUNTRY, IS_FRAUD, _SOURCE_FILE, _SOURCE_ROW
)
FROM (
  SELECT $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12,
         METADATA$FILENAME, METADATA$FILE_ROW_NUMBER
  FROM @BRONZE.RAW_DATA_STAGE/transactions/
)
FILE_FORMAT = (FORMAT_NAME = 'BRONZE.CSV_RAW_FORMAT')
ON_ERROR    = 'ABORT_STATEMENT';

-- ---------------------------------------------------------------------
-- 5. Verification
-- ---------------------------------------------------------------------
SELECT 'CUSTOMERS_RAW'    AS table_name, COUNT(*) AS row_count FROM BRONZE.CUSTOMERS_RAW
UNION ALL
SELECT 'TRANSACTIONS_RAW' AS table_name, COUNT(*) AS row_count FROM BRONZE.TRANSACTIONS_RAW;
