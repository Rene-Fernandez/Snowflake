-- =====================================================================
-- 50_rag_retrieval_generation.sql   |   8 min   |   Snowsight worksheet
-- Retrieval first (no LLM), then generation grounded on what was retrieved.
-- =====================================================================
USE SECONDARY ROLES NONE;
USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;

-- ▶ CELL 5.1  Retrieval, no LLM. The question never says "clause" or "mandatory". Expect the step-up chunk (clause 4.1, above USD 5,000).
SELECT r.value:chunk_id::STRING AS chunk_id,
       r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity,
       LEFT(r.value:chunk_text::STRING, 140) AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
  'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
  '{"query": "is step-up authentication required for a 7,000 dollar payment", "columns": ["chunk_id", "chunk_text"], "limit": 3}'
))['results'])) r;

-- ▶ CELL 5.2  Wording differs from the PDF on purpose: semantic, not keyword
SELECT r.value:chunk_id::STRING AS chunk_id,
       r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity,
       LEFT(r.value:chunk_text::STRING, 140) AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
  'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
  '{"query": "buying electronics abroad while identity verification is still pending", "columns": ["chunk_id", "chunk_text"], "limit": 3}'
))['results'])) r;

-- ▶ CELL 5.3  LAB, the lesson that shaped the app. ONE long query about a whole transaction...
SELECT r.value:chunk_id::STRING AS chunk_id,
       r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity,
       LEFT(r.value:chunk_text::STRING, 100) AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
  'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
  '{"query": "cross-border transaction of 7143 USD by a MASS_MARKET customer at an ELECTRONICS merchant, KYC pending, customer rated HIGH", "columns": ["chunk_id", "chunk_text"], "limit": 3}'
))['results'])) r;

-- ▶ CELL 5.4  ...versus one small question per facet, merged. This is exactly what the Streamlit app does
--             (it loops in Python; SEARCH_PREVIEW needs a constant query string, so here each facet is its own SELECT).
SELECT 'transaction limits' AS facet, r.value:chunk_id::STRING AS chunk_id,
       r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity, LEFT(r.value:chunk_text::STRING, 90) AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
  'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
  '{"query": "cross-border transaction limit for a MASS_MARKET customer, USD 7,143 in MX", "columns": ["chunk_id", "chunk_text"], "limit": 2}'))['results'])) r
UNION ALL
SELECT 'step-up authentication' AS facet, r.value:chunk_id::STRING AS chunk_id,
       r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity, LEFT(r.value:chunk_text::STRING, 90) AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
  'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
  '{"query": "is step-up authentication required for a USD 7,143 payment (ONLINE channel)", "columns": ["chunk_id", "chunk_text"], "limit": 2}'))['results'])) r
UNION ALL
SELECT 'merchant category' AS facet, r.value:chunk_id::STRING AS chunk_id,
       r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity, LEFT(r.value:chunk_text::STRING, 90) AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
  'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
  '{"query": "purchase of USD 7,143 at a ELECTRONICS merchant, high-risk merchant category", "columns": ["chunk_id", "chunk_text"], "limit": 2}'))['results'])) r
UNION ALL
SELECT 'risk rating / anomaly' AS facet, r.value:chunk_id::STRING AS chunk_id,
       r.value:"@scores":cosine_similarity::FLOAT AS cosine_similarity, LEFT(r.value:chunk_text::STRING, 90) AS chunk_text
FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
  'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
  '{"query": "customer with a HIGH risk rating or an amount far above the customer average", "columns": ["chunk_id", "chunk_text"], "limit": 2}'))['results'])) r
ORDER BY cosine_similarity DESC;

-- ▶ CELL 5.5  Generation, grounded. The prompt contains ONLY retrieved clauses plus behavioural facts (no names, no card numbers).
-- LAB: try 'claude-sonnet-4-5' or 'mistral-large2' and compare (availability depends on region)
SET model = 'llama3.1-70b';

WITH hits AS (
  SELECT PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
    '{"query": "cross-border transaction of 6,200 USD by a MASS_MARKET customer at an ELECTRONICS merchant", "columns": ["chunk_id", "chunk_text"], "limit": 4}'
  ))['results'] AS results
),
context AS (
  SELECT LISTAGG(r.value:chunk_text::STRING, '\n---\n') AS clauses
  FROM hits, LATERAL FLATTEN(hits.results) r
)
SELECT AI_COMPLETE(
  $model,
  'You are a fraud compliance assistant. Answer ONLY from the policy clauses below and cite the clause numbers. '
  || 'If the clauses do not answer the question, say so.' || CHR(10) || CHR(10)
  || 'Policy clauses:' || CHR(10) || clauses || CHR(10) || CHR(10)
  || 'Question: A MASS_MARKET customer made a cross-border purchase of USD 6,200 at an ELECTRONICS merchant. '
  || 'Which policy rules apply and what must happen?'
) AS grounded_answer
FROM context;

-- ▶ CELL 5.6  LAB, the abstention test (uses the $model variable set in 5.5). A question the PDF does not answer. A grounded prompt should say so, not invent a rule.
WITH hits AS (
  SELECT PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE',
    '{"query": "what is the maximum cryptocurrency withdrawal per day", "columns": ["chunk_id", "chunk_text"], "limit": 3}'
  ))['results'] AS results
),
context AS (
  SELECT LISTAGG(r.value:chunk_text::STRING, '\n---\n') AS clauses
  FROM hits, LATERAL FLATTEN(hits.results) r
)
SELECT AI_COMPLETE(
  $model,
  'You are a fraud compliance assistant. Answer ONLY from the policy clauses below and cite the clause numbers. '
  || 'If the clauses do not answer the question, say so.' || CHR(10) || CHR(10)
  || 'Policy clauses:' || CHR(10) || clauses || CHR(10) || CHR(10)
  || 'Question: What is the maximum cryptocurrency withdrawal per day?'
) AS grounded_answer
FROM context;
