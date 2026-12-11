-- =====================================================================
-- 40_rag_pipeline.sql   |   10 min   |   Snowsight worksheet   |   the core of the talk
-- PDF on a stage --> AI_PARSE_DOCUMENT --> chunks --> Cortex Search service
-- The production objects already exist (make rag-setup). Every cell here is a read or a TEMPORARY
-- table, so you can run it live without touching them. Same logic as scripts/08_rag_cortex_search_setup.sql.
-- =====================================================================
USE SECONDARY ROLES NONE;
USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
USE SCHEMA FINTECH_PROD.GOLD;

-- ▶ CELL 4.1  STEP 0, the document lives on an internal stage with a directory table.
--             (PUT does not run in a worksheet. To upload live: Catalog > FINTECH_PROD > GOLD > Stages >
--              POLICY_DOCS_STAGE > + Files. It is already uploaded, so just show the listing.)
SELECT relative_path, size, last_modified FROM DIRECTORY(@FINTECH_PROD.GOLD.POLICY_DOCS_STAGE);

-- ▶ CELL 4.2  STEP A, parse. One function call, no OCR service to run. LAYOUT mode keeps headings and tables as markdown.
--             Temporary table: it disappears with the session. Takes a few seconds.
CREATE OR REPLACE TEMPORARY TABLE FINTECH_PROD.GOLD.DEMO_POLICY_TEXT AS
SELECT
  'fintech_fraud_compliance_policy_2026.pdf' AS doc_name,
  REPLACE(
    AI_PARSE_DOCUMENT(
      TO_FILE('@FINTECH_PROD.GOLD.POLICY_DOCS_STAGE', 'fintech_fraud_compliance_policy_2026.pdf'),
      {'mode': 'LAYOUT'}
    ):content::STRING,
    CHR(38) || 'amp;', CHR(38)) AS content;

SELECT doc_name, LENGTH(content) AS characters, LEFT(content, 500) AS preview FROM FINTECH_PROD.GOLD.DEMO_POLICY_TEXT;

-- ▶ CELL 4.3  STEP B, chunk. Markdown-aware split, 600 characters, 100 overlap. Read-only preview.
SELECT c.index + 1 AS chunk_no, LENGTH(c.value::STRING) AS characters, LEFT(c.value::STRING, 80) AS starts_with
FROM FINTECH_PROD.GOLD.DEMO_POLICY_TEXT d,
     LATERAL FLATTEN(SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER(d.content, 'markdown', 600, 100)) c
ORDER BY chunk_no;

-- ▶ CELL 4.4  LAB: chunk size is a design decision. Same text, bigger chunks. How many chunks now, and how long?
SELECT COUNT(*) AS chunks, AVG(LENGTH(c.value::STRING))::INT AS avg_characters
FROM FINTECH_PROD.GOLD.DEMO_POLICY_TEXT d,
     LATERAL FLATTEN(SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER(d.content, 'markdown', 1500, 100)) c;
SELECT COUNT(*) AS chunks, AVG(LENGTH(c.value::STRING))::INT AS avg_characters
FROM FINTECH_PROD.GOLD.DEMO_POLICY_TEXT d,
     LATERAL FLATTEN(SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER(d.content, 'markdown', 600, 100)) c;

-- ▶ CELL 4.5  What is actually indexed: the chunk table (change tracking on, loaded with INSERT OVERWRITE
--             so the search service keeps pointing at the same table)
SELECT chunk_id, LENGTH(chunk_text) AS characters, LEFT(chunk_text, 70) AS starts_with
FROM FINTECH_PROD.GOLD.POLICY_CHUNKS ORDER BY chunk_id;

-- ▶ CELL 4.6  STEP C, the index is one object. Hybrid vector + keyword, refreshed on a target lag, no vector database to run.
SHOW CORTEX SEARCH SERVICES LIKE 'FRAUD_POLICY_SEARCH_SERVICE' IN SCHEMA FINTECH_PROD.GOLD;
DESCRIBE CORTEX SEARCH SERVICE FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE;
