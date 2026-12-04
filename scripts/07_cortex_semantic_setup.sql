-- =====================================================================
-- 07_cortex_semantic_setup.sql
-- GenAI on the GOLD layer:
--   1. A Snowflake SEMANTIC VIEW over FCT_TRANSACTIONS, DIM_CUSTOMERS and
--      AGG_CUSTOMER_RISK_SUMMARY, with business definitions, synonyms and
--      metrics (fraud rate, cross-border volume, elevated risk count). Cortex
--      Analyst answers natural-language questions against it.
--   2. Sample queries: the semantic view queried with plain SQL (no AI needed),
--      and AI_COMPLETE writing a fraud investigation summary per flagged
--      transaction.
--
-- Semantic view vs. stage YAML: Snowflake recommends semantic views for new
-- work (schema-level RBAC, no YAML file on a stage). The YAML below is the
-- semantic view specification, passed to SYSTEM$CREATE_SEMANTIC_VIEW_FROM_YAML.
--
-- AI_COMPLETE, not SNOWFLAKE.CORTEX.COMPLETE: new accounts are blocked from the
-- legacy SNOWFLAKE.CORTEX.* functions ("Please migrate to AI Functions and use
-- AI_COMPLETE instead"). AI_COMPLETE is its documented replacement. AI functions
-- may also be restricted on trial accounts (they worked on this account when
-- tested on 2026-12-04). Sections 3-4 need AI_COMPLETE to be available.
-- Sections 1-2 (semantic view and plain SQL over it) do not use AI functions.
--
-- Prerequisites (terraform apply of terraform/streamlit.tf + roles.tf):
--   * RL_DATA_ENGINEER holds CREATE SEMANTIC VIEW on FINTECH_PROD.GOLD
--   * RL_DATA_ANALYST holds the SNOWFLAKE.CORTEX_USER database role
--
-- Run as SVC_DBT_EXEC (role RL_DATA_ENGINEER), from the repository root:
--       snow sql -c fintech_dbt -f scripts/07_cortex_semantic_setup.sql
--
-- PII stays out of the model on purpose: email, phone, date of birth, national
-- ID and card number are not exposed to Cortex Analyst or put in any prompt.
-- =====================================================================

USE ROLE RL_DATA_ENGINEER;
USE WAREHOUSE WH_DBT_M;
USE SCHEMA FINTECH_PROD.GOLD;

-- ---------------------------------------------------------------------
-- 1. Validate, then create the semantic view (re-running replaces it and
--    keeps its grants)
-- ---------------------------------------------------------------------
SET semantic_yaml = $$
name: FINTECH_RISK_ANALYTICS
description: >
  Card transaction, customer and risk analytics for a fintech. Revenue and
  volume count COMPLETED transactions only (DECLINED, PENDING and REVERSED are
  excluded). A customer is "elevated risk" when the risk rating is HIGH or the
  customer has at least one fraud-flagged transaction of any status.
tables:
  - name: transactions
    description: One row per card transaction, enriched with customer attributes.
    base_table:
      database: FINTECH_PROD
      schema: GOLD
      table: FCT_TRANSACTIONS
    primary_key:
      columns:
        - transaction_id
    dimensions:
      - name: transaction_id
        description: Unique transaction identifier.
        expr: transactions.transaction_id
        data_type: TEXT
      - name: customer_id
        description: Identifier of the customer who made the transaction.
        expr: transactions.customer_id
        data_type: TEXT
      - name: merchant_name
        synonyms: ["merchant", "store", "vendor"]
        description: Name of the merchant.
        expr: transactions.merchant_name
        data_type: TEXT
      - name: merchant_category
        synonyms: ["category", "merchant type", "spend category", "industry"]
        description: Merchant category, for example GROCERY, TRAVEL or ECOMMERCE.
        expr: transactions.merchant_category
        data_type: TEXT
      - name: channel
        synonyms: ["payment channel", "payment method"]
        description: How the card was used. One of POS, ONLINE, MOBILE_WALLET, ATM.
        expr: transactions.channel
        data_type: TEXT
      - name: status
        synonyms: ["transaction status", "outcome"]
        description: COMPLETED, DECLINED, PENDING or REVERSED. Only COMPLETED counts as revenue.
        expr: transactions.status
        data_type: TEXT
      - name: transaction_country
        synonyms: ["country", "merchant country", "location"]
        description: Two-letter country code where the transaction took place.
        expr: transactions.transaction_country
        data_type: TEXT
      - name: customer_country
        synonyms: ["home country", "country of residence"]
        description: Two-letter country code where the customer lives.
        expr: transactions.customer_country
        data_type: TEXT
      - name: customer_segment
        synonyms: ["segment", "customer tier"]
        description: Customer segment. One of MASS_MARKET, AFFLUENT, PREMIUM, SMALL_BUSINESS.
        expr: transactions.customer_segment
        data_type: TEXT
      - name: risk_rating
        synonyms: ["risk level", "risk band", "customer risk"]
        description: Customer risk rating. One of LOW, MEDIUM, HIGH.
        expr: transactions.risk_rating
        data_type: TEXT
      - name: is_fraud
        synonyms: ["flagged as fraud", "fraudulent", "fraud flag"]
        description: TRUE when the transaction is flagged as fraud.
        expr: transactions.is_fraud
        data_type: BOOLEAN
      - name: is_cross_border
        synonyms: ["cross border", "international", "foreign transaction"]
        description: TRUE when the transaction country differs from the customer's home country.
        expr: transactions.is_cross_border
        data_type: BOOLEAN
    time_dimensions:
      - name: transaction_date
        synonyms: ["date", "day", "when"]
        description: Calendar date of the transaction.
        expr: transactions.transaction_date
        data_type: DATE
    facts:
      - name: amount
        synonyms: ["transaction amount", "value", "spend"]
        description: Transaction amount in USD.
        expr: transactions.amount
        data_type: NUMBER
    metrics:
      - name: total_volume
        synonyms: ["volume", "revenue", "net revenue", "spend", "total spend"]
        description: Total amount of COMPLETED transactions in USD.
        expr: SUM(CASE WHEN transactions.status = 'COMPLETED' THEN transactions.amount ELSE 0 END)
      - name: completed_transaction_count
        synonyms: ["completed transactions", "successful transactions"]
        description: Number of COMPLETED transactions.
        expr: COUNT_IF(transactions.status = 'COMPLETED')
      - name: transaction_count
        synonyms: ["number of transactions", "transactions"]
        description: Number of transactions of any status.
        expr: COUNT(transactions.transaction_id)
      - name: fraud_transaction_count
        synonyms: ["fraud count", "fraudulent transactions", "flagged transactions"]
        description: Number of COMPLETED transactions flagged as fraud.
        expr: COUNT_IF(transactions.status = 'COMPLETED' AND transactions.is_fraud)
      - name: fraud_rate
        synonyms: ["fraud percentage", "fraud ratio", "flagged fraud rate"]
        description: Share of COMPLETED transactions flagged as fraud, between 0 and 1.
        expr: COUNT_IF(transactions.status = 'COMPLETED' AND transactions.is_fraud) / NULLIF(COUNT_IF(transactions.status = 'COMPLETED'), 0)
      - name: cross_border_volume
        synonyms: ["international volume", "foreign volume", "cross border spend"]
        description: Total amount of COMPLETED cross-border transactions in USD.
        expr: SUM(CASE WHEN transactions.status = 'COMPLETED' AND transactions.is_cross_border THEN transactions.amount ELSE 0 END)
  - name: customers
    description: One row per customer with activity totals and a risk flag. Personal data is intentionally not exposed.
    base_table:
      database: FINTECH_PROD
      schema: GOLD
      table: DIM_CUSTOMERS
    primary_key:
      columns:
        - customer_id
    dimensions:
      - name: customer_id
        description: Unique customer identifier.
        expr: customers.customer_id
        data_type: TEXT
      - name: customer_segment
        synonyms: ["segment", "customer tier"]
        description: Customer segment. One of MASS_MARKET, AFFLUENT, PREMIUM, SMALL_BUSINESS.
        expr: customers.customer_segment
        data_type: TEXT
      - name: risk_rating
        synonyms: ["risk level", "risk band"]
        description: Customer risk rating. One of LOW, MEDIUM, HIGH.
        expr: customers.risk_rating
        data_type: TEXT
      - name: kyc_status
        synonyms: ["KYC", "verification status", "identity verification"]
        description: Know-your-customer status. One of VERIFIED, PENDING, EXPIRED, REJECTED.
        expr: customers.kyc_status
        data_type: TEXT
      - name: home_country
        synonyms: ["country", "country of residence"]
        description: Two-letter country code where the customer lives.
        expr: customers.country
        data_type: TEXT
      - name: is_elevated_risk
        synonyms: ["high risk customer", "elevated risk", "risky customer", "flagged customer"]
        description: TRUE when the rating is HIGH or the customer has at least one fraud-flagged transaction of any status.
        expr: customers.is_elevated_risk
        data_type: BOOLEAN
    facts:
      - name: credit_score
        description: Credit score of the customer.
        expr: customers.credit_score
        data_type: NUMBER
      - name: customer_total_spend
        description: Total COMPLETED spend of the customer in USD.
        expr: customers.total_spend
        data_type: NUMBER
    metrics:
      - name: customer_count
        synonyms: ["number of customers", "customers"]
        description: Number of customers.
        expr: COUNT(customers.customer_id)
      - name: elevated_risk_count
        synonyms: ["elevated risk customers", "high risk customers", "number of risky customers"]
        description: Number of customers flagged as elevated risk.
        expr: COUNT_IF(customers.is_elevated_risk)
      - name: avg_credit_score
        synonyms: ["average credit score", "mean credit score"]
        description: Average credit score.
        expr: AVG(customers.credit_score)
  - name: risk_summary
    description: Pre-aggregated customer risk rollup by segment and risk rating (dbt model agg_customer_risk_summary).
    base_table:
      database: FINTECH_PROD
      schema: GOLD
      table: AGG_CUSTOMER_RISK_SUMMARY
    dimensions:
      - name: rollup_segment
        description: Customer segment of the rollup row.
        expr: risk_summary.customer_segment
        data_type: TEXT
      - name: rollup_risk_rating
        description: Risk rating of the rollup row.
        expr: risk_summary.risk_rating
        data_type: TEXT
    facts:
      - name: rollup_customers
        description: Customers in the rollup row.
        expr: risk_summary.customer_count
        data_type: NUMBER
      - name: rollup_spend
        description: Completed spend in the rollup row in USD.
        expr: risk_summary.total_spend
        data_type: NUMBER
      - name: rollup_fraud
        description: Fraud-flagged transactions in the rollup row.
        expr: risk_summary.fraud_transaction_count
        data_type: NUMBER
      - name: rollup_elevated
        description: Elevated-risk customers in the rollup row.
        expr: risk_summary.elevated_risk_customers
        data_type: NUMBER
    metrics:
      - name: rollup_total_spend
        synonyms: ["segment spend", "risk band spend"]
        description: Completed spend from the pre-aggregated risk rollup in USD.
        expr: SUM(risk_summary.total_spend)
      - name: rollup_elevated_risk_customers
        synonyms: ["elevated risk by segment"]
        description: Elevated-risk customers from the pre-aggregated risk rollup.
        expr: SUM(risk_summary.elevated_risk_customers)
relationships:
  - name: transactions_to_customers
    left_table: transactions
    right_table: customers
    relationship_columns:
      - left_column: customer_id
        right_column: customer_id
$$;

CALL SYSTEM$CREATE_SEMANTIC_VIEW_FROM_YAML('FINTECH_PROD.GOLD', $semantic_yaml, TRUE);   -- verify only
CALL SYSTEM$CREATE_SEMANTIC_VIEW_FROM_YAML('FINTECH_PROD.GOLD', $semantic_yaml, FALSE);  -- create

-- Cortex Analyst and plain SQL need SELECT on the semantic view. There is no
-- GRANT here on purpose: GOLD is a managed access schema, where only the schema
-- owner can grant on objects (not even the object's owner). RL_DATA_ANALYST gets
-- SELECT on all and future semantic views from terraform/roles.tf. The data
-- underneath stays protected by the masking and row access policies, which are
-- evaluated for whoever runs the query.

-- ---------------------------------------------------------------------
-- 2. Plain SQL over the semantic view (no AI functions needed)
--    Cortex Analyst generates exactly this kind of query from a question.
-- ---------------------------------------------------------------------
-- Fraud rate and volume by merchant category
SELECT * FROM SEMANTIC_VIEW(
  FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS
  DIMENSIONS transactions.merchant_category
  METRICS transactions.fraud_rate, transactions.total_volume
) ORDER BY fraud_rate DESC;

-- Cross-border volume and elevated-risk customers by segment
SELECT * FROM SEMANTIC_VIEW(
  FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS
  DIMENSIONS customers.customer_segment
  METRICS customers.elevated_risk_count, customers.customer_count
) ORDER BY elevated_risk_count DESC;

-- ---------------------------------------------------------------------
-- 3. AI_COMPLETE: a fraud investigation summary per flagged transaction
--    Needs AI functions to be available on the account (they can be restricted
--    on trial accounts) and the SNOWFLAKE.CORTEX_USER database role. The prompt carries behavioural
--    facts only: no names, card numbers or other personal data.
--    Change the model if it is not available in your region.
-- ---------------------------------------------------------------------
SET model = 'llama3.1-70b';

WITH customer_baseline AS (
  SELECT customer_id,
         AVG(amount)                       AS avg_amount,
         MAX(amount)                       AS max_amount,
         COUNT(DISTINCT transaction_country) AS countries_used
  FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS
  WHERE status = 'COMPLETED'
  GROUP BY customer_id
),
flagged AS (
  SELECT f.transaction_id, f.amount, f.merchant_category, f.channel,
         f.transaction_country, f.customer_country, f.is_cross_border,
         d.customer_segment, d.risk_rating, d.kyc_status, d.credit_score,
         d.transaction_count, d.fraud_transaction_count,
         b.avg_amount, b.max_amount, b.countries_used
  FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS f
  JOIN FINTECH_PROD.GOLD.DIM_CUSTOMERS d ON d.customer_id = f.customer_id
  JOIN customer_baseline b ON b.customer_id = f.customer_id
  WHERE f.is_fraud AND f.status = 'COMPLETED'
  ORDER BY f.amount DESC
  LIMIT 3
)
SELECT
  transaction_id,
  amount,
  AI_COMPLETE(
    $model,
    'You are a fraud analyst assistant. Using ONLY the facts below, write 3 short bullet points explaining why this card transaction looks anomalous, '
    || 'then one line with a recommended next step. Do not invent facts. This is decision support, not a verdict.\n'
    || 'Transaction: amount USD ' || ROUND(amount, 2) || ', merchant category ' || merchant_category || ', channel ' || channel
    || ', transaction country ' || transaction_country || ', customer home country ' || customer_country
    || ', cross-border ' || is_cross_border || '.\n'
    || 'Customer: segment ' || customer_segment || ', risk rating ' || risk_rating || ', KYC ' || kyc_status
    || ', credit score ' || credit_score || ', ' || transaction_count || ' transactions, ' || fraud_transaction_count || ' flagged as fraud.\n'
    || 'Customer baseline: average completed amount USD ' || ROUND(avg_amount, 2) || ', largest USD ' || ROUND(max_amount, 2)
    || ', used ' || countries_used || ' countries.'
  ) AS fraud_investigation_summary
FROM flagged;

-- ---------------------------------------------------------------------
-- 4. Same idea, one call that asks for a structured verdict
-- ---------------------------------------------------------------------
-- The legacy equivalent, blocked on new accounts, was:
--   SELECT SNOWFLAKE.CORTEX.COMPLETE('llama3.1-70b', '<prompt>');
SELECT AI_COMPLETE(
  $model,
  'Classify this transaction risk as LOW, MEDIUM or HIGH and give a one-sentence reason. '
  || 'Facts: amount USD 1850, 9.4x the customer average of USD 197, cross-border, customer risk rating HIGH, KYC EXPIRED. '
  || 'Answer in the form RISK: <level> - <reason>.'
) AS verdict;
