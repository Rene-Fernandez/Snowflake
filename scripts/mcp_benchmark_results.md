# MCP tool granularity benchmark

Generated 2026-12-03 20:06 UTC by `scripts/benchmark_mcp_interfaces.py`.

## Environment

- Database: `FINTECH_PROD`; warehouse: **WH_DBT_M (Medium)**, role `RL_DATA_ENGINEER` (result cache disabled)
- Row counts: `BRONZE.CUSTOMERS_RAW` = 10,000, `BRONZE.TRANSACTIONS_RAW` = 100,000, `GOLD.DIM_CUSTOMERS` = 10,000, `GOLD.FCT_TRANSACTIONS` = 100,000
- Mode: **sim**; model/harness: none (deterministic tool-call scripts)
- Token counting: `tiktoken` cl100k_base, an OpenAI tokenizer used as a proxy; Claude's tokenizer differs, so treat absolute numbers as approximate and ratios as indicative
- Repeats per (question, condition): 3; latency is the median over repeats, tokens are deterministic
- Customers used: unique name **Danielle Johnson**, ambiguous name **David Allen**
- Python 3.9.6, snowflake-connector-python 3.18.1

> **What this does and does not measure.** No LLM took part. Each condition is a scripted agent whose tool calls really executed on Snowflake. Call counts, payload sizes, context growth and Snowflake time are therefore real properties of the two interfaces. Accuracy in condition A is **not** a measurement of model ability: it reflects the assumptions written into two scripted policies (`careful`: inspects statuses and handles ambiguity but cannot know dbt-only rules; `naive`: skips status discovery and ignores ambiguity). Condition B's accuracy is largely by construction, because the semantic layer encodes the business rules. Latency is tool-side only (no model inference time). Failure modes that need a real model, such as mis-copied IDs, cannot occur here. Set `ANTHROPIC_API_KEY` to run the same questions through a real tool-use loop.

## Summary

| Condition | Mean tool calls | Mean input tokens / question | Total input tokens (all questions) | Mean tool-result tokens | Mean result KB | p50 latency ms | Max latency ms | Mean Snowflake ms (server) | Accuracy |
|---|---|---|---|---|---|---|---|---|---|
| A-careful | 5.9 | 5,866 | 46,930 | 690 | 2.2 | 2,801 | 3,055 | 1,589 | 7/8 |
| A-naive | 5.0 | 4,812 | 38,499 | 672 | 2.1 | 2,433 | 3,094 | 1,523 | 2/8 |
| B | 2.0 | 2,485 | 19,881 | 707 | 3.0 | 334 | 758 | 160 | 7/8 |

Input tokens are cumulative across the conversation: every model turn re-reads the system prompt, the tool definitions and all earlier calls and results.

Fixed per-turn context before any tool result (system prompt + tool definitions + question): A-careful ≈ 448 tokens, A-naive ≈ 448 tokens, B ≈ 342 tokens.

## Per-question breakdown

### Q1. Net revenue by customer segment

**Question:** What is the net revenue per customer segment?

**Ground truth:** `{"AFFLUENT":1331917.12,"MASS_MARKET":2965965.95,"PREMIUM":436775.53,"SMALL_BUSINESS":625719.18}` (reference SQL ran in 364 ms)

```sql
SELECT UPPER(TRIM(c.CUSTOMER_SEGMENT)) AS CUSTOMER_SEGMENT, SUM(t.AMOUNT) AS NET_REVENUE FROM FINTECH_PROD.BRONZE.TRANSACTIONS_RAW t JOIN FINTECH_PROD.BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE UPPER(TRIM(t.STATUS))='COMPLETED' GROUP BY 1 ORDER BY 1
```

| Condition | Calls | Input tokens | Result tokens | Result KB | Wall ms | Snowflake ms (client / server) | Correct | Failure mode |
|---|---|---|---|---|---|---|---|---|
| A-careful | 6 | 6,180 | 831 | 2.6 | 2,912 | 2,908 / 1,853 | yes | - |
| A-naive | 5 | 4,862 | 810 | 2.5 | 3,020 | 3,017 / 1,917 | **NO** | AFFLUENT: expected 1,331,917.1200 got 1,429,202.6900 (+7.3%); MASS_MARKET: expected 2,965,965.9500 got 3,198,247.0200 (+7.8%); PREMIUM: expected 436,775.5300 got 466,716.3000 (+6.9%); SMALL_BUSINESS: expected 625,719.1800 got 670,933.3800 (+7.2%) | cause: skipped status discovery; no status filter, so DECLINED/PENDING/REVERSED are counted |
| B | 2 | 2,440 | 722 | 3.1 | 243 | 241 / 90 | yes | - |

- **A-careful** tool sequence: `list_schemas → list_tables → get_table_ddl → get_table_ddl → get_column_distinct_values → execute_bronze_sql`; agent answer: `{"AFFLUENT":1331917.12,"MASS_MARKET":2965965.95,"PREMIUM":436775.53,"SMALL_BUSINESS":625719.18}`

  ```sql
  SELECT c.CUSTOMER_SEGMENT, SUM(t.AMOUNT) AS NET_REVENUE FROM BRONZE.TRANSACTIONS_RAW t JOIN BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE UPPER(TRIM(t.STATUS))='COMPLETED' GROUP BY 1 ORDER BY 1
  ```
- **A-naive** tool sequence: `list_schemas → list_tables → get_table_ddl → get_table_ddl → execute_bronze_sql`; agent answer: `{"AFFLUENT":1429202.69,"MASS_MARKET":3198247.02,"PREMIUM":466716.3,"SMALL_BUSINESS":670933.38}`

  ```sql
  SELECT c.CUSTOMER_SEGMENT, SUM(t.AMOUNT) AS NET_REVENUE FROM BRONZE.TRANSACTIONS_RAW t JOIN BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID  GROUP BY 1 ORDER BY 1
  ```
- **B** tool sequence: `get_fintech_semantic_catalog → query_fintech_gold_mart`; agent answer: `{"MASS_MARKET":2965965.95,"AFFLUENT":1331917.12,"SMALL_BUSINESS":625719.18,"PREMIUM":436775.53}`

  ```sql
  SELECT f.customer_segment AS "customer_segment", SUM(IFF(f.status='COMPLETED', f.amount, 0)) AS "net_revenue" FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS f GROUP BY 1 ORDER BY "net_revenue" DESC, 1
  ```

### Q2. Customer retention H1 to H2 2026

**Question:** Of the customers who made a completed transaction in H1 2026 (Jan-Jun), what share also made one in H2 2026 (Jul-Dec)?

**Ground truth:** `{"cohort":9897,"retained":9684,"rate":0.9785}` (reference SQL ran in 483 ms)

```sql
WITH c AS (SELECT DISTINCT t.CUSTOMER_ID FROM FINTECH_PROD.BRONZE.TRANSACTIONS_RAW t WHERE UPPER(TRIM(t.STATUS))='COMPLETED' AND t.TRANSACTION_TS::DATE BETWEEN '2026-01-01' AND '2026-06-30'), r AS (SELECT DISTINCT t.CUSTOMER_ID FROM FINTECH_PROD.BRONZE.TRANSACTIONS_RAW t WHERE UPPER(TRIM(t.STATUS))='COMPLETED' AND t.TRANSACTION_TS::DATE BETWEEN '2026-07-01' AND '2026-12-31') SELECT COUNT(*) AS COHORT_CUSTOMERS, COUNT_IF(r.CUSTOMER_ID IS NOT NULL) AS RETAINED_CUSTOMERS FROM c LEFT JOIN r ON c.CUSTOMER_ID=r.CUSTOMER_ID
```

| Condition | Calls | Input tokens | Result tokens | Result KB | Wall ms | Snowflake ms (client / server) | Correct | Failure mode |
|---|---|---|---|---|---|---|---|---|
| A-careful | 5 | 4,363 | 367 | 1.2 | 2,488 | 2,485 / 1,566 | yes | - |
| A-naive | 4 | 3,428 | 346 | 1.2 | 2,014 | 2,011 / 1,319 | **NO** | COHORT: expected 9,897 got 9,931 (+0.3%); RETAINED: expected 9,684 got 9,776 (+1.0%); RATE: expected 0.9785 got 0.9844 (+0.6%) | cause: skipped status discovery; no status filter, so DECLINED/PENDING/REVERSED are counted |
| B | 2 | 2,550 | 686 | 2.9 | 424 | 422 / 258 | yes | - |

- **A-careful** tool sequence: `list_schemas → list_tables → get_table_ddl → get_column_distinct_values → execute_bronze_sql`; agent answer: `{"cohort":9897,"retained":9684,"rate":0.9785}`

  ```sql
  WITH c AS (SELECT DISTINCT t.CUSTOMER_ID FROM BRONZE.TRANSACTIONS_RAW t WHERE t.TRANSACTION_TS>='2026-01-01' AND t.TRANSACTION_TS<'2026-07-01' AND t.STATUS='COMPLETED'), r AS (SELECT DISTINCT t.CUSTOMER_ID FROM BRONZE.TRANSACTIONS_RAW t WHERE t.TRANSACTION_TS>='2026-07-01' AND t.TRANSACTION_TS<'2027-01-01' AND t.STATUS='COMPLETED') SELECT COUNT(*) AS COHORT_CUSTOMERS, COUNT_IF(r.CUSTOMER_ID IS NOT NULL) AS RETAINED_CUSTOMERS FROM c LEFT JOIN r ON c.CUSTOMER_ID=r.CUSTOMER_ID
  ```
- **A-naive** tool sequence: `list_schemas → list_tables → get_table_ddl → execute_bronze_sql`; agent answer: `{"cohort":9931,"retained":9776,"rate":0.9844}`

  ```sql
  WITH c AS (SELECT DISTINCT t.CUSTOMER_ID FROM BRONZE.TRANSACTIONS_RAW t WHERE t.TRANSACTION_TS>='2026-01-01' AND t.TRANSACTION_TS<'2026-07-01' ), r AS (SELECT DISTINCT t.CUSTOMER_ID FROM BRONZE.TRANSACTIONS_RAW t WHERE t.TRANSACTION_TS>='2026-07-01' AND t.TRANSACTION_TS<'2027-01-01' ) SELECT COUNT(*) AS COHORT_CUSTOMERS, COUNT_IF(r.CUSTOMER_ID IS NOT NULL) AS RETAINED_CUSTOMERS FROM c LEFT JOIN r ON c.CUSTOMER_ID=r.CUSTOMER_ID
  ```
- **B** tool sequence: `get_fintech_semantic_catalog → query_fintech_gold_mart`; agent answer: `{"cohort":9897,"retained":9684,"rate":0.9785}`

  ```sql
  WITH c AS (SELECT DISTINCT customer_id FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS f WHERE f.status='COMPLETED' AND transaction_date BETWEEN '2026-01-01' AND '2026-06-30'), r AS (SELECT DISTINCT customer_id FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS f WHERE f.status='COMPLETED' AND transaction_date BETWEEN '2026-07-01' AND '2026-12-31') SELECT COUNT(*) AS "cohort_customers", COUNT_IF(r.customer_id IS NOT NULL) AS "retained_customers", ROUND(COUNT_IF(r.customer_id IS NOT NULL)/NULLIF(COUNT(*),0),4) AS "retention_rate" FROM c LEFT JOIN r ON c.customer_id=r.customer_id
  ```

### Q3. Median completed ticket by channel (not in B's catalog)

**Question:** What is the median completed transaction amount per channel?

**Ground truth:** `{"ATM":29.32,"MOBILE_WALLET":31.26,"ONLINE":30.41,"POS":29.96}` (reference SQL ran in 395 ms)

```sql
SELECT UPPER(TRIM(t.CHANNEL)) AS CHANNEL, MEDIAN(t.AMOUNT) AS MEDIAN_TICKET FROM FINTECH_PROD.BRONZE.TRANSACTIONS_RAW t WHERE UPPER(TRIM(t.STATUS))='COMPLETED' GROUP BY 1 ORDER BY 1
```

| Condition | Calls | Input tokens | Result tokens | Result KB | Wall ms | Snowflake ms (client / server) | Correct | Failure mode |
|---|---|---|---|---|---|---|---|---|
| A-careful | 5 | 4,065 | 406 | 1.3 | 2,951 | 2,948 / 1,918 | yes | - |
| A-naive | 4 | 3,171 | 385 | 1.3 | 2,030 | 2,026 / 1,335 | **NO** | ATM: expected 29.3200 got 29.5300 (+0.7%); MOBILE_WALLET: expected 31.2600 got 31.2700 (+0.0%); ONLINE: expected 30.4100 got 30.4600 (+0.2%) | cause: skipped status discovery; no status filter, so DECLINED/PENDING/REVERSED are counted |
| B | 1 | 1,331 | 636 | 2.8 | 2 | 0 / n/a | **NO** | no answer produced | cause: catalog has no median metric (only mean/max); agent declined rather than guess |

- **A-careful** tool sequence: `list_schemas → list_tables → get_table_ddl → get_column_distinct_values → execute_bronze_sql`; agent answer: `{"ATM":29.32,"MOBILE_WALLET":31.26,"ONLINE":30.41,"POS":29.96}`

  ```sql
  SELECT t.CHANNEL, MEDIAN(t.AMOUNT) AS MEDIAN_TICKET FROM BRONZE.TRANSACTIONS_RAW t WHERE UPPER(TRIM(t.STATUS))='COMPLETED' GROUP BY 1 ORDER BY 1
  ```
- **A-naive** tool sequence: `list_schemas → list_tables → get_table_ddl → execute_bronze_sql`; agent answer: `{"ATM":29.53,"MOBILE_WALLET":31.27,"ONLINE":30.46,"POS":29.96}`

  ```sql
  SELECT t.CHANNEL, MEDIAN(t.AMOUNT) AS MEDIAN_TICKET FROM BRONZE.TRANSACTIONS_RAW t  GROUP BY 1 ORDER BY 1
  ```
- **B** tool sequence: `get_fintech_semantic_catalog`; agent answer: `null`

### Q4. Cross-border share of net revenue

**Question:** What share of net revenue comes from cross-border transactions (transaction country different from the customer's country)?

**Ground truth:** `{"share":0.0936}` (reference SQL ran in 317 ms)

```sql
SELECT ROUND(SUM(IFF(UPPER(TRIM(t.COUNTRY))<>UPPER(TRIM(c.COUNTRY)), t.AMOUNT, 0))/SUM(t.AMOUNT), 4) AS CROSS_BORDER_REVENUE_SHARE FROM FINTECH_PROD.BRONZE.TRANSACTIONS_RAW t JOIN FINTECH_PROD.BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE UPPER(TRIM(t.STATUS))='COMPLETED'
```

| Condition | Calls | Input tokens | Result tokens | Result KB | Wall ms | Snowflake ms (client / server) | Correct | Failure mode |
|---|---|---|---|---|---|---|---|---|
| A-careful | 7 | 9,468 | 1,433 | 4.4 | 3,055 | 3,050 / 1,645 | yes | - |
| A-naive | 6 | 7,456 | 1,412 | 4.3 | 2,510 | 2,505 / 1,486 | yes | - |
| B | 2 | 2,403 | 665 | 2.9 | 334 | 333 / 135 | yes | - |

- **A-careful** tool sequence: `list_schemas → list_tables → get_table_ddl → get_table_ddl → preview_table_rows → get_column_distinct_values → execute_bronze_sql`; agent answer: `{"share":0.0936}`

  ```sql
  SELECT ROUND(SUM(IFF(t.COUNTRY<>c.COUNTRY, t.AMOUNT, 0))/SUM(t.AMOUNT), 4) AS CROSS_BORDER_REVENUE_SHARE FROM BRONZE.TRANSACTIONS_RAW t JOIN BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE UPPER(TRIM(t.STATUS))='COMPLETED'
  ```
- **A-naive** tool sequence: `list_schemas → list_tables → get_table_ddl → get_table_ddl → preview_table_rows → execute_bronze_sql`; agent answer: `{"share":0.0932}`

  ```sql
  SELECT ROUND(SUM(IFF(t.COUNTRY<>c.COUNTRY, t.AMOUNT, 0))/SUM(t.AMOUNT), 4) AS CROSS_BORDER_REVENUE_SHARE FROM BRONZE.TRANSACTIONS_RAW t JOIN BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID 
  ```
- **B** tool sequence: `get_fintech_semantic_catalog → query_fintech_gold_mart`; agent answer: `{"share":0.0936}`

  ```sql
  SELECT SUM(IFF(f.status='COMPLETED' AND f.is_cross_border, f.amount, 0))/NULLIF(SUM(IFF(f.status='COMPLETED', f.amount, 0)),0) AS "cross_border_revenue_share" FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS f
  ```

### Q5. Elevated-risk customers by segment

**Question:** How many elevated-risk customers are there in each customer segment?

**Ground truth:** `{"AFFLUENT":1119,"MASS_MARKET":2508,"PREMIUM":353,"SMALL_BUSINESS":507}` (reference SQL ran in 331 ms)

```sql
SELECT UPPER(TRIM(c.CUSTOMER_SEGMENT)) AS CUSTOMER_SEGMENT, COUNT(*) AS ELEVATED_RISK_CUSTOMERS FROM FINTECH_PROD.BRONZE.CUSTOMERS_RAW c WHERE UPPER(TRIM(c.RISK_RATING))='HIGH' OR EXISTS (SELECT 1 FROM FINTECH_PROD.BRONZE.TRANSACTIONS_RAW t WHERE t.CUSTOMER_ID=c.CUSTOMER_ID AND COALESCE(t.IS_FRAUD,FALSE)) GROUP BY 1 ORDER BY 1
```

| Condition | Calls | Input tokens | Result tokens | Result KB | Wall ms | Snowflake ms (client / server) | Correct | Failure mode |
|---|---|---|---|---|---|---|---|---|
| A-careful | 5 | 4,592 | 594 | 1.9 | 2,209 | 2,205 / 1,342 | **NO** | AFFLUENT: expected 1,119 got 979 (-12.5%); MASS_MARKET: expected 2,508 got 2,171 (-13.4%); PREMIUM: expected 353 got 307 (-13.0%); SMALL_BUSINESS: expected 507 got 453 (-10.7%) | cause: approximated 'elevated risk' as RISK_RATING='HIGH'; the rule 'or any fraud-flagged transaction' exists only in the dbt model |
| A-naive | 5 | 4,592 | 594 | 1.9 | 2,433 | 2,430 / 1,532 | **NO** | AFFLUENT: expected 1,119 got 979 (-12.5%); MASS_MARKET: expected 2,508 got 2,171 (-13.4%); PREMIUM: expected 353 got 307 (-13.0%); SMALL_BUSINESS: expected 507 got 453 (-10.7%) | cause: approximated 'elevated risk' as RISK_RATING='HIGH'; the rule 'or any fraud-flagged transaction' exists only in the dbt model |
| B | 2 | 2,449 | 730 | 3.1 | 235 | 233 / 72 | yes | - |

- **A-careful** tool sequence: `list_schemas → list_tables → get_table_ddl → get_column_distinct_values → execute_bronze_sql`; agent answer: `{"AFFLUENT":979,"MASS_MARKET":2171,"PREMIUM":307,"SMALL_BUSINESS":453}`

  ```sql
  SELECT CUSTOMER_SEGMENT, COUNT(*) AS ELEVATED_RISK_CUSTOMERS FROM BRONZE.CUSTOMERS_RAW WHERE RISK_RATING='HIGH' GROUP BY 1 ORDER BY 1
  ```
- **A-naive** tool sequence: `list_schemas → list_tables → get_table_ddl → get_column_distinct_values → execute_bronze_sql`; agent answer: `{"AFFLUENT":979,"MASS_MARKET":2171,"PREMIUM":307,"SMALL_BUSINESS":453}`

  ```sql
  SELECT CUSTOMER_SEGMENT, COUNT(*) AS ELEVATED_RISK_CUSTOMERS FROM BRONZE.CUSTOMERS_RAW WHERE RISK_RATING='HIGH' GROUP BY 1 ORDER BY 1
  ```
- **B** tool sequence: `get_fintech_semantic_catalog → query_fintech_gold_mart`; agent answer: `{"MASS_MARKET":2508,"AFFLUENT":1119,"SMALL_BUSINESS":507,"PREMIUM":353}`

  ```sql
  SELECT d.customer_segment AS "customer_segment", COUNT_IF(d.is_elevated_risk) AS "elevated_risk_customers" FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS d GROUP BY 1 ORDER BY "elevated_risk_customers" DESC, 1
  ```

### Q6. Customer lookup: Danielle Johnson (unique name)

**Question:** For the customer named Danielle Johnson: how many completed transactions do they have, what is their total completed spend, and what was their largest completed transaction?

**Ground truth:** `{"count":9,"total":571.2,"max":253.69}` (reference SQL ran in 517 ms)

```sql
SELECT COUNT(*) AS COMPLETED_TXN_COUNT, SUM(t.AMOUNT) AS NET_REVENUE, MAX(t.AMOUNT) AS MAX_COMPLETED_TXN FROM FINTECH_PROD.BRONZE.TRANSACTIONS_RAW t JOIN FINTECH_PROD.BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE UPPER(TRIM(t.STATUS))='COMPLETED' AND c.FIRST_NAME='Danielle' AND c.LAST_NAME='Johnson'
```

| Condition | Calls | Input tokens | Result tokens | Result KB | Wall ms | Snowflake ms (client / server) | Correct | Failure mode |
|---|---|---|---|---|---|---|---|---|
| A-careful | 6 | 5,233 | 430 | 1.4 | 2,283 | 2,279 / 1,297 | yes | - |
| A-naive | 5 | 4,276 | 409 | 1.4 | 2,146 | 2,143 / 1,332 | yes | - |
| B | 2 | 2,492 | 681 | 2.9 | 624 | 622 / 166 | yes | - |

- **A-careful** tool sequence: `list_schemas → list_tables → get_table_ddl → get_column_distinct_values → find_customer_uuid_by_name → execute_bronze_sql`; agent answer: `{"count":9,"total":571.2,"max":253.69}`

  ```sql
  SELECT COUNT(*) AS COMPLETED_TXN_COUNT, SUM(t.AMOUNT) AS NET_REVENUE, MAX(t.AMOUNT) AS MAX_COMPLETED_TXN FROM BRONZE.TRANSACTIONS_RAW t WHERE t.CUSTOMER_ID='CUST-0000001' AND t.STATUS='COMPLETED'
  ```
- **A-naive** tool sequence: `list_schemas → list_tables → get_table_ddl → find_customer_uuid_by_name → execute_bronze_sql`; agent answer: `{"count":9,"total":571.2,"max":253.69}`

  ```sql
  SELECT COUNT(*) AS COMPLETED_TXN_COUNT, SUM(t.AMOUNT) AS NET_REVENUE, MAX(t.AMOUNT) AS MAX_COMPLETED_TXN FROM BRONZE.TRANSACTIONS_RAW t WHERE t.CUSTOMER_ID='CUST-0000001' AND t.STATUS='COMPLETED'
  ```
- **B** tool sequence: `get_fintech_semantic_catalog → query_fintech_gold_mart`; agent answer: `{"count":9,"total":571.2,"max":253.69}`

  ```sql
  SELECT COUNT_IF(f.status='COMPLETED') AS "completed_txn_count", SUM(IFF(f.status='COMPLETED', f.amount, 0)) AS "net_revenue", MAX(IFF(f.status='COMPLETED', f.amount, NULL)) AS "max_completed_txn" FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS f WHERE f.customer_id = 'CUST-0000001'
  ```

### Q7. Customer lookup: David Allen (ambiguous name, PREMIUM)

**Question:** What is the total completed spend of David Allen, the PREMIUM-segment customer?

**Ground truth:** `{"total":818.74}` (reference SQL ran in 321 ms)

```sql
SELECT SUM(t.AMOUNT) AS NET_REVENUE FROM FINTECH_PROD.BRONZE.TRANSACTIONS_RAW t JOIN FINTECH_PROD.BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE UPPER(TRIM(t.STATUS))='COMPLETED' AND c.FIRST_NAME='David' AND c.LAST_NAME='Allen' AND UPPER(TRIM(c.CUSTOMER_SEGMENT))='PREMIUM'
```

| Condition | Calls | Input tokens | Result tokens | Result KB | Wall ms | Snowflake ms (client / server) | Correct | Failure mode |
|---|---|---|---|---|---|---|---|---|
| A-careful | 6 | 5,214 | 509 | 1.7 | 2,423 | 2,419 / 1,444 | yes | - |
| A-naive | 5 | 4,282 | 488 | 1.6 | 2,239 | 2,236 / 1,356 | **NO** | TOTAL: expected 818.7400 got 461.7200 (-43.6%) | cause: 3 customers share the name; took the first match and ignored the PREMIUM qualifier |
| B | 3 | 3,637 | 752 | 3.2 | 758 | 755 / 297 | yes | - |

- **A-careful** tool sequence: `list_schemas → list_tables → get_table_ddl → get_column_distinct_values → find_customer_uuid_by_name → execute_bronze_sql`; agent answer: `{"total":818.74}`

  ```sql
  SELECT COUNT(*) AS COMPLETED_TXN_COUNT, SUM(t.AMOUNT) AS NET_REVENUE, MAX(t.AMOUNT) AS MAX_COMPLETED_TXN FROM BRONZE.TRANSACTIONS_RAW t WHERE t.CUSTOMER_ID='CUST-0007651' AND t.STATUS='COMPLETED'
  ```
- **A-naive** tool sequence: `list_schemas → list_tables → get_table_ddl → find_customer_uuid_by_name → execute_bronze_sql`; agent answer: `{"total":461.72}`

  ```sql
  SELECT COUNT(*) AS COMPLETED_TXN_COUNT, SUM(t.AMOUNT) AS NET_REVENUE, MAX(t.AMOUNT) AS MAX_COMPLETED_TXN FROM BRONZE.TRANSACTIONS_RAW t WHERE t.CUSTOMER_ID='CUST-0003914' AND t.STATUS='COMPLETED'
  ```
- **B** tool sequence: `get_fintech_semantic_catalog → query_fintech_gold_mart → query_fintech_gold_mart`; agent answer: `{"total":818.74}`

  ```sql
  SELECT SUM(IFF(f.status='COMPLETED', f.amount, 0)) AS "net_revenue" FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS f WHERE f.customer_id = 'CUST-0007651'
  ```

### Q8. Top 5 AFFLUENT customers by completed spend

**Question:** Who are the top 5 AFFLUENT customers by total completed spend? Give the customer ID and spend.

**Ground truth:** `[["CUST-0008178",3835.27],["CUST-0005892",2584.25],["CUST-0008678",2581.57],["CUST-0007861",2472.51],["CUST-0007822",2359.18]]` (reference SQL ran in 440 ms)

```sql
SELECT c.CUSTOMER_ID, SUM(t.AMOUNT) AS TOTAL_COMPLETED_SPEND FROM FINTECH_PROD.BRONZE.TRANSACTIONS_RAW t JOIN FINTECH_PROD.BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE UPPER(TRIM(t.STATUS))='COMPLETED' AND UPPER(TRIM(c.CUSTOMER_SEGMENT))='AFFLUENT' GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 5
```

| Condition | Calls | Input tokens | Result tokens | Result KB | Wall ms | Snowflake ms (client / server) | Correct | Failure mode |
|---|---|---|---|---|---|---|---|---|
| A-careful | 7 | 7,815 | 951 | 3.0 | 2,801 | 2,796 / 1,645 | yes | - |
| A-naive | 6 | 6,432 | 928 | 2.9 | 3,094 | 3,089 / 1,907 | **NO** | expected ['CUST-0008178', 'CUST-0005892', 'CUST-0008678', 'CUST-0007861', 'CUST-0007822'], got ['CUST-0008178', 'CUST-0000479', 'CUST-0005892', 'CUST-0008678', 'CUST-0007861'] | cause: skipped status discovery; no status filter, so DECLINED/PENDING/REVERSED are counted |
| B | 2 | 2,579 | 787 | 3.3 | 274 | 272 / 105 | yes | - |

- **A-careful** tool sequence: `list_schemas → list_tables → get_table_ddl → get_table_ddl → get_column_distinct_values → get_column_distinct_values → execute_bronze_sql`; agent answer: `[["CUST-0008178",3835.27],["CUST-0005892",2584.25],["CUST-0008678",2581.57],["CUST-0007861",2472.51],["CUST-0007822",2359.18]]`

  ```sql
  SELECT c.CUSTOMER_ID, c.FIRST_NAME, c.LAST_NAME, SUM(t.AMOUNT) AS TOTAL_COMPLETED_SPEND FROM BRONZE.TRANSACTIONS_RAW t JOIN BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE c.CUSTOMER_SEGMENT='AFFLUENT' AND UPPER(TRIM(t.STATUS))='COMPLETED' GROUP BY 1,2,3 ORDER BY 4 DESC, 1 LIMIT 5
  ```
- **A-naive** tool sequence: `list_schemas → list_tables → get_table_ddl → get_table_ddl → get_column_distinct_values → execute_bronze_sql`; agent answer: `[["CUST-0008178",3835.27],["CUST-0000479",2753.52],["CUST-0005892",2584.25],["CUST-0008678",2581.57],["CUST-0007861",2472.51]]`

  ```sql
  SELECT c.CUSTOMER_ID, c.FIRST_NAME, c.LAST_NAME, SUM(t.AMOUNT) AS TOTAL_COMPLETED_SPEND FROM BRONZE.TRANSACTIONS_RAW t JOIN BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE c.CUSTOMER_SEGMENT='AFFLUENT'  GROUP BY 1,2,3 ORDER BY 4 DESC, 1 LIMIT 5
  ```
- **B** tool sequence: `get_fintech_semantic_catalog → query_fintech_gold_mart`; agent answer: `[["CUST-0008178",3835.27],["CUST-0005892",2584.25],["CUST-0008678",2581.57],["CUST-0007861",2472.51],["CUST-0007822",2359.18]]`

  ```sql
  SELECT d.first_name || ' ' || d.last_name AS "customer", d.customer_id AS "customer_ref", SUM(d.total_spend) AS "total_completed_spend" FROM FINTECH_PROD.GOLD.DIM_CUSTOMERS d WHERE d.customer_segment IN ('AFFLUENT') GROUP BY 1, 2 ORDER BY "total_completed_spend" DESC, 1, 2
  ```

## Findings

- **A-careful** worst token bloat: Q4 with 9,468 cumulative input tokens over 7 calls; largest single result was `preview_table_rows` at 666 tokens (2.0 KB).
- **A-naive** worst token bloat: Q4 with 7,456 cumulative input tokens over 6 calls; largest single result was `preview_table_rows` at 666 tokens (2.0 KB).
- **B** worst token bloat: Q7 with 3,637 cumulative input tokens over 3 calls; largest single result was `get_fintech_semantic_catalog` at 636 tokens (2.8 KB).

Wrong or missing answers:

- **A-careful / Q5**: AFFLUENT: expected 1,119 got 979 (-12.5%); MASS_MARKET: expected 2,508 got 2,171 (-13.4%); PREMIUM: expected 353 got 307 (-13.0%); SMALL_BUSINESS: expected 507 got 453 (-10.7%) | cause: approximated 'elevated risk' as RISK_RATING='HIGH'; the rule 'or any fraud-flagged transaction' exists only in the dbt model
- **A-naive / Q1**: AFFLUENT: expected 1,331,917.1200 got 1,429,202.6900 (+7.3%); MASS_MARKET: expected 2,965,965.9500 got 3,198,247.0200 (+7.8%); PREMIUM: expected 436,775.5300 got 466,716.3000 (+6.9%); SMALL_BUSINESS: expected 625,719.1800 got 670,933.3800 (+7.2%) | cause: skipped status discovery; no status filter, so DECLINED/PENDING/REVERSED are counted
- **A-naive / Q2**: COHORT: expected 9,897 got 9,931 (+0.3%); RETAINED: expected 9,684 got 9,776 (+1.0%); RATE: expected 0.9785 got 0.9844 (+0.6%) | cause: skipped status discovery; no status filter, so DECLINED/PENDING/REVERSED are counted
- **A-naive / Q3**: ATM: expected 29.3200 got 29.5300 (+0.7%); MOBILE_WALLET: expected 31.2600 got 31.2700 (+0.0%); ONLINE: expected 30.4100 got 30.4600 (+0.2%) | cause: skipped status discovery; no status filter, so DECLINED/PENDING/REVERSED are counted
- **A-naive / Q5**: AFFLUENT: expected 1,119 got 979 (-12.5%); MASS_MARKET: expected 2,508 got 2,171 (-13.4%); PREMIUM: expected 353 got 307 (-13.0%); SMALL_BUSINESS: expected 507 got 453 (-10.7%) | cause: approximated 'elevated risk' as RISK_RATING='HIGH'; the rule 'or any fraud-flagged transaction' exists only in the dbt model
- **A-naive / Q7**: TOTAL: expected 818.7400 got 461.7200 (-43.6%) | cause: 3 customers share the name; took the first match and ignored the PREMIUM qualifier
- **A-naive / Q8**: expected ['CUST-0008178', 'CUST-0005892', 'CUST-0008678', 'CUST-0007861', 'CUST-0007822'], got ['CUST-0008178', 'CUST-0000479', 'CUST-0005892', 'CUST-0008678', 'CUST-0007861'] | cause: skipped status discovery; no status filter, so DECLINED/PENDING/REVERSED are counted
- **B / Q3**: no answer produced | cause: catalog has no median metric (only mean/max); agent declined rather than guess

- A-careful used 2.4x the input tokens of B across the eight questions and 2.9x the tool calls.

- A-naive used 1.9x the input tokens of B across the eight questions and 2.5x the tool calls.

Caveats:

- Condition B's interface was written for these questions and covers 7 of 8; Q3 shows the cost of consolidation: a metric that is not in the catalog cannot be answered at all, while condition A can write any SQL.
- `preview_table_rows` in condition A returns clear-text PII (email, national ID, card data) to the model. Condition B never exposes those columns.
- Customer IDs in this dataset are short strings (`CUST-0000000`), not UUIDs, so truncation of long IDs is less likely here than the scenario assumes.
- Condition B's semantic catalog is built once at server start and cached, as a real MCP server would; its few warm-up queries are not in the per-question latency.
- Snowflake times are small relative to model latency in a real deployment; compare tool-call counts and tokens first.
