-- =====================================================================
-- 08_rag_cortex_search_setup.sql
-- Native RAG over an unstructured PDF, entirely inside Snowflake:
--
--   PDF on a stage --> parse to text --> split into chunks --> Cortex Search
--   (Step 0)           (Step A)          (Step B)              (Step C)
--
-- Source document: data/policies/fintech_fraud_compliance_policy_2026.pdf,
-- built by scripts/generate_policy_pdf.py (a fictional fraud policy whose
-- thresholds match the mock transaction data).
--
-- Run it with `make rag-setup` from the repository root (the PUT path below is
-- relative to the directory you run it from). Run `make tf-apply` first: it
-- grants CREATE CORTEX SEARCH SERVICE to RL_DATA_ENGINEER and USAGE on the
-- service to the analyst and app roles (terraform/streamlit.tf).
--
-- Trial-account notes (read before you run it):
--   * Steps 0, B and C need no LLM. SPLIT_TEXT_RECURSIVE_CHARACTER and Cortex
--     Search are not part of the blocked legacy functions.
--   * Step A: SNOWFLAKE.CORTEX.PARSE_DOCUMENT is a legacy function and is
--     blocked on new accounts ("New accounts are blocked from using legacy
--     SNOWFLAKE.CORTEX functions"). Its replacement is AI_PARSE_DOCUMENT, with
--     the same LAYOUT mode, and that is what this script calls. If your account
--     does not allow AI functions either, parse the PDF outside Snowflake, PUT
--     the resulting .txt on the stage and load it with
--       SELECT $1 FROM @FINTECH_PROD.GOLD.POLICY_DOCS_STAGE/policy.txt
--     then continue with Step B unchanged.
--   * Section 4 (AI_COMPLETE) is the only part that generates text with an LLM.
--     It is kept apart so that everything above it still runs if AI_COMPLETE is
--     restricted on your account.
--
-- The Snowflake CLI treats "&name" as a template variable, so this script never
-- writes an ampersand: CHR(38) is used where one is needed.
-- =====================================================================

USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
USE SCHEMA FINTECH_PROD.GOLD;

-- ---------------------------------------------------------------------
-- Step 0. Stage with a directory table, and upload the PDF
-- ---------------------------------------------------------------------
-- Server-side encryption is required for files that Cortex functions read.
CREATE STAGE IF NOT EXISTS FINTECH_PROD.GOLD.POLICY_DOCS_STAGE
  DIRECTORY = (ENABLE = TRUE)
  ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE')
  COMMENT = 'Internal fraud and compliance policy documents for the RAG demo';

-- AUTO_COMPRESS=FALSE keeps the file name unchanged (no .gz suffix).
PUT file://data/policies/fintech_fraud_compliance_policy_2026.pdf @FINTECH_PROD.GOLD.POLICY_DOCS_STAGE
  AUTO_COMPRESS = FALSE OVERWRITE = TRUE;

ALTER STAGE FINTECH_PROD.GOLD.POLICY_DOCS_STAGE REFRESH;

SELECT relative_path, size, last_modified
FROM DIRECTORY(@FINTECH_PROD.GOLD.POLICY_DOCS_STAGE);

-- ---------------------------------------------------------------------
-- Step A. Extract the text from the PDF
-- ---------------------------------------------------------------------
-- Legacy form requested in the design (blocked on new accounts):
--   SNOWFLAKE.CORTEX.PARSE_DOCUMENT(@FINTECH_PROD.GOLD.POLICY_DOCS_STAGE,
--     'fintech_fraud_compliance_policy_2026.pdf', {'mode': 'LAYOUT'}):content::STRING
-- Current form: AI_PARSE_DOCUMENT on a FILE value, LAYOUT mode (keeps headings
-- and tables as markdown).
--
-- Cleaning: the parser HTML-escapes ampersands and returns the running page
-- header and footer as text; both are removed so they do not pollute chunks.
CREATE OR REPLACE TEMPORARY TABLE policy_doc_text AS
WITH parsed AS (
  SELECT
    'fintech_fraud_compliance_policy_2026.pdf' AS doc_name,
    AI_PARSE_DOCUMENT(
      TO_FILE('@FINTECH_PROD.GOLD.POLICY_DOCS_STAGE', 'fintech_fraud_compliance_policy_2026.pdf'),
      {'mode': 'LAYOUT'}
    ):content::STRING AS raw_text
),
lines AS (
  SELECT p.doc_name, f.index AS line_no, f.value::STRING AS line
  FROM parsed p, LATERAL FLATTEN(SPLIT(p.raw_text, CHR(10))) f
)
SELECT
  doc_name,
  REPLACE(REPLACE(
    ARRAY_TO_STRING(ARRAY_AGG(line) WITHIN GROUP (ORDER BY line_no), CHR(10)),
    CHR(38) || 'amp;', CHR(38)),
    CHR(38) || 'gt;', '>') AS content
FROM lines
WHERE line NOT LIKE 'Confidential - internal use only - Page %'
  AND NOT (line ILIKE 'Global Fintech Fraud Detection%Escalation Policy (v2026.1)' AND line NOT LIKE '#%')
GROUP BY doc_name;

SELECT doc_name, LENGTH(content) AS characters, LEFT(content, 300) AS preview
FROM policy_doc_text;

-- ---------------------------------------------------------------------
-- Step B. Split into overlapping chunks
-- ---------------------------------------------------------------------
-- Format 'markdown' splits on the clause headings first, so most chunks hold one
-- or two policy clauses. 600 characters per chunk with a 100 character overlap.
--
-- The table is created once and reloaded with INSERT OVERWRITE (never CREATE OR
-- REPLACE), so the Cortex Search service in Step C keeps pointing at the same
-- table and picks changes up on its next refresh. Change tracking is required
-- by Cortex Search.
CREATE TABLE IF NOT EXISTS FINTECH_PROD.GOLD.POLICY_CHUNKS (
  chunk_id   VARCHAR       NOT NULL,
  doc_name   VARCHAR       NOT NULL,
  chunk_text VARCHAR       NOT NULL,
  updated_at TIMESTAMP_LTZ NOT NULL
)
CHANGE_TRACKING = TRUE
COMMENT = 'Chunks of the fraud and compliance policy PDF, indexed by FRAUD_POLICY_SEARCH_SERVICE';

INSERT OVERWRITE INTO FINTECH_PROD.GOLD.POLICY_CHUNKS (chunk_id, doc_name, chunk_text, updated_at)
SELECT
  d.doc_name || '#' || LPAD((c.index + 1)::STRING, 3, '0') AS chunk_id,
  d.doc_name,
  TRIM(c.value::STRING)                                     AS chunk_text,
  CURRENT_TIMESTAMP()                                       AS updated_at
FROM policy_doc_text d,
     LATERAL FLATTEN(SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER(d.content, 'markdown', 600, 100)) c
WHERE LENGTH(TRIM(c.value::STRING)) > 40;

SELECT chunk_id, LENGTH(chunk_text) AS characters, LEFT(chunk_text, 90) AS starts_with
FROM FINTECH_PROD.GOLD.POLICY_CHUNKS
ORDER BY chunk_id;

-- ---------------------------------------------------------------------
-- Step C. Cortex Search service over the chunks
-- ---------------------------------------------------------------------
-- Hybrid (vector + keyword) index on chunk_text. doc_name and chunk_id are
-- returned with each hit. The service refreshes at most once a day and builds
-- its index with WH_ANALYTICS_L.
-- IF NOT EXISTS: the grants made by Terraform (future grants on the schema)
-- are lost if the service is replaced.
CREATE CORTEX SEARCH SERVICE IF NOT EXISTS FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE
  ON chunk_text
  ATTRIBUTES doc_name, chunk_id
  WAREHOUSE = WH_ANALYTICS_L
  TARGET_LAG = '1 day'
  COMMENT = 'Semantic search over the fraud and compliance policy PDF'
AS (
  SELECT chunk_id, doc_name, chunk_text
  FROM FINTECH_PROD.GOLD.POLICY_CHUNKS
);

-- The first index build takes a minute or two. Wait until the service is ready:
--   SHOW CORTEX SEARCH SERVICES LIKE 'FRAUD_POLICY_SEARCH_SERVICE' IN SCHEMA FINTECH_PROD.GOLD;
--   (indexing_state = 'ACTIVE' and serving_state = 'ACTIVE')
DESCRIBE CORTEX SEARCH SERVICE FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE;

-- ---------------------------------------------------------------------
-- Section 3. Retrieval: semantic search over the PDF (no LLM involved)
-- ---------------------------------------------------------------------
-- 3a. A MASS_MARKET customer abroad: should return clause 3.1 (single limits by
--     segment), 3.3 and 3.4.
SELECT
  r.value:chunk_id::STRING    AS chunk_id,
  r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity,
  LEFT(r.value:chunk_text::STRING, 160)      AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(
  SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
    '{"query": "cross-border transaction limit for a MASS_MARKET customer", "columns": ["chunk_id", "chunk_text"], "limit": 3}'
  ))['results'])) r;

-- 3b. Large amount: should return clause 4.1 (mandatory step-up above USD 5,000).
SELECT
  r.value:chunk_id::STRING    AS chunk_id,
  r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity,
  LEFT(r.value:chunk_text::STRING, 160)      AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(
  SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
    '{"query": "is step-up authentication required for a 7,000 dollar payment", "columns": ["chunk_id", "chunk_text"], "limit": 3}'
  ))['results'])) r;

-- 3c. How fast must a card be frozen: should return clauses 7.1 and 7.2.
SELECT
  r.value:chunk_id::STRING    AS chunk_id,
  r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity,
  LEFT(r.value:chunk_text::STRING, 160)      AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(
  SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
    '{"query": "how quickly must we freeze a card after confirmed fraud", "columns": ["chunk_id", "chunk_text"], "limit": 3}'
  ))['results'])) r;

-- 3d. Merchant category and KYC questions (wording differs from the PDF on purpose).
SELECT
  r.value:chunk_id::STRING    AS chunk_id,
  r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity,
  LEFT(r.value:chunk_text::STRING, 160)      AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(
  SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
    '{"query": "buying electronics abroad while identity verification is still pending", "columns": ["chunk_id", "chunk_text"], "limit": 3}'
  ))['results'])) r;

-- ---------------------------------------------------------------------
-- Section 4. Generation: the answer, grounded in the retrieved clauses (LLM)
-- ---------------------------------------------------------------------
-- Needs AI_COMPLETE. If it is restricted on your account the statement fails
-- with a clear error; Sections 0 to 3 above are unaffected. The Streamlit app
-- does the same thing for the selected transaction.
WITH hits AS (
  SELECT PARSE_JSON(
    SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
      'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
      '{"query": "cross-border transaction of 6,200 USD by a MASS_MARKET customer at an ELECTRONICS merchant", "columns": ["chunk_id", "chunk_text"], "limit": 4}'
    ))['results'] AS results
),
context AS (
  SELECT LISTAGG(r.value:chunk_text::STRING, '\n---\n') AS clauses
  FROM hits, LATERAL FLATTEN(hits.results) r
)
SELECT AI_COMPLETE(
  'llama3.1-70b',
  'You are a fraud compliance assistant. Answer ONLY from the policy clauses below and cite the clause numbers. '
  || 'If the clauses do not answer the question, say so.' || CHR(10) || CHR(10)
  || 'Policy clauses:' || CHR(10) || clauses || CHR(10) || CHR(10)
  || 'Question: A MASS_MARKET customer made a cross-border purchase of USD 6,200 at an ELECTRONICS merchant. '
  || 'Which policy rules apply and what must happen?'
) AS grounded_answer
FROM context;
