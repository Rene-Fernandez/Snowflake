# Demo Presentation Guide

A speaker's guide for the Snowflake Fintech demo. Total time: about 45 minutes plus Q&A. Every step lists what to say, what to run and what the audience should notice.

## Before you go on stage (10 minutes, off-camera)

Run these once, in a terminal opened at the repository root.

```bash
cd /Users/rfernandez/workspace/Snowflake
set -a; . ./.env; set +a
make check                                   # key permissions, tools, .env
snow sql -c fintech_dbt -q "SELECT CURRENT_USER(), CURRENT_ROLE()"
```

Checklist:

- [ ] Terminal font is large, with a dark theme and the prompt shortened.
- [ ] Snowsight is open and signed in as an admin on the account, with these tabs ready:
  - Catalog > Database Explorer > `FINTECH_PROD`
  - Monitoring > Query History
  - Transformation > Projects (dbt Projects on Snowflake)
  - Monitoring > Task History
- [ ] Warehouses are suspended, so the audience can see them resume. Check with `SHOW WAREHOUSES;`.
- [ ] Do a full dry run of the multicluster script (step 6) once. It takes about 3 minutes, so you want to know it works. `ACCOUNT_USAGE` cost views lag by hours, so do not plan to show fresh credits from it.
- [ ] Keep `TASK_DBT_RUN` suspended (the daily schedule is deliberately off). You will trigger it manually.
- [ ] Have the repository open in your editor on `terraform/governance.tf`.
- [ ] **GenAI and app segment (6), one-time setup.** The two `apply` commands ask you to type `yes`; the other commands run without asking and create or replace objects:
  1. `make tf-streamlit-bootstrap-plan`, review, then `make tf-streamlit-bootstrap-apply` (creates `RL_STREAMLIT_APP` and its grants; the `streamlit` provider alias needs that role first).
  2. `make tf-apply` (stage, Streamlit app, Cortex grants, region mapping for the app role, and `SELECT` for analysts on semantic views; `GOLD` is a managed access schema, so that grant must come from Terraform and cannot be run from script 07).
  3. `make streamlit-deploy` (uploads the app files to `FINTECH_PROD.GOLD.STREAMLIT_STAGE`).
  4. `make cortex-setup` (creates the semantic view and runs the sample queries; if AI functions are restricted on the account it stops at the first `AI_COMPLETE` call, after the semantic view and its queries have worked).
  5. `make rag-setup` (generates the policy PDF, uploads it to `@FINTECH_PROD.GOLD.POLICY_DOCS_STAGE`, parses it, chunks it and creates the Cortex Search service `FRAUD_POLICY_SEARCH_SERVICE`). Run `make tf-apply` first: it grants `CREATE CORTEX SEARCH SERVICE` and `USAGE` on the service. The first index build takes a minute or two; check `SHOW CORTEX SEARCH SERVICES IN SCHEMA FINTECH_PROD.GOLD;` until `indexing_state` and `serving_state` are `ACTIVE`.
  6. Run `make streamlit-deploy` again after any change to the app files (it uploads the current code, including the RAG panel), then open the app once in Snowsight so the first load is warm.
- [ ] **Check whether AI functions work on this account.** Run `SELECT AI_COMPLETE('llama3.1-70b', 'Reply with: ready');`. AI functions can be restricted on trial accounts; on this account `AI_COMPLETE` and `AI_PARSE_DOCUMENT` both worked when tested on 2026-12-04, but check again before presenting. If it fails, present the AI parts as a walkthrough (see segment 6) and do not claim live AI output. If the model name is rejected, pick another one in the sidebar dropdown.
- [ ] **Optional, for a live persona switch in Snowsight.** As `ACCOUNTADMIN`: `GRANT ROLE RL_ANALYST_NA TO USER <your_user>;` (and `RL_ANALYST_EU`, `RL_DATA_ANALYST`). Undo with `REVOKE`. The demo roles are otherwise granted only to `SVC_ADMIN`, which cannot sign in to Snowsight.

## The story in one sentence

"A bank-grade data platform where ingestion, transformation, governance, cost control and recovery and GenAI all run inside Snowflake, with no external ETL or orchestrator, and the foundation is code."

## Agenda

| # | Segment | Time | Proof point |
|---|---------|------|-------------|
| 0 | Context and architecture | 3 min | One slide or the README diagram |
| 1 | Foundation as code (Terraform) | 4 min | RBAC hierarchy, warehouses, `terraform plan` shows no changes |
| 2 | Data and dbt inside Snowflake | 6 min | Task graph runs, 6 models, 24 tests |
| 3 | Governance: masking and row access | 7 min | Same query, four different answers |
| 4 | FinOps: monitors and multi-cluster | 6 min | Monitors, cost views, clusters scaling out |
| 5 | Resilience: Time Travel, UNDROP, clones | 7 min | Restore, undrop, zero bytes cloned |
| 6 | GenAI, policy RAG and Streamlit fraud app | 10 min | Semantic layer, PDF to Cortex Search, cited policy clauses, masked app |
| 7 | Wrap-up | 2 min | Decisions and next steps |

---

## 0. Context and architecture (3 min)

**Say:** Generic fintech domain: card transactions, customer profiles, risk analytics. Medallion layout: `BRONZE` raw, `SILVER` cleansed, `GOLD` business marts, `GOV` for policies and tags. Two databases, `FINTECH_PROD` and `FINTECH_DEV`.

**Hard constraints to call out** (these are the design, not footnotes):

- Pure Snowflake. No external ETL or orchestrator.
- dbt runs inside Snowflake and is scheduled by Snowflake Tasks.
- No secrets in the repo. Key-pair authentication only, private keys outside the repo.

**Show:** the role hierarchy from the README.

```
RL_DATA_ANALYST -> RL_DATA_ENGINEER -> RL_SYSADMIN_FINTECH -> SYSADMIN
RL_GOVERNANCE_ADMIN ------------------> RL_SYSADMIN_FINTECH
```

## 1. Foundation as code (4 min)

**Say:** Roles, warehouses, databases, schemas, grants, policies, tags and monitors are all Terraform. Nothing was clicked together.

**Run:**

```bash
make tf-plan
```

**Notice:** the plan reports no changes. The deployed account matches the code exactly.

**Show in Snowsight:** the four warehouses. Point out that `WH_ANALYTICS_L` is multi-cluster (1 to 3) and every warehouse has a 60 s auto-suspend and a resource monitor.

**If asked about the bootstrap:** the `fintech` provider alias uses a role that Terraform itself creates, so the very first apply is a targeted one. This is documented in the README.

## 2. Data and dbt inside Snowflake (6 min)

**Say:** Mock data lands in `BRONZE` (customers and 100k transactions). dbt builds staging views in `SILVER` and marts in `GOLD`. dbt runs as a native dbt project object inside Snowflake, not on a laptop or a CI server.

**Show in Snowsight:** Projects > `FINTECH_DBT`. Then in your editor, `dbt_project/models/` (2 staging models, 4 marts, tests).

**Run the pipeline from the task graph:**

```bash
snow sql -c fintech_dbt -q "EXECUTE TASK FINTECH_PROD.OPS.TASK_DBT_RUN"
```

**Show in Snowsight:** Task History. `TASK_DBT_RUN` runs `dbt run`, then `TASK_DBT_TEST` runs automatically `AFTER` it. Expected result: 6 of 6 models pass, 24 of 24 tests pass.

**Say:** The daily schedule (`0 6 * * * UTC`) is defined but intentionally suspended, so a demo account does not spend credits unattended. One `ALTER TASK ... RESUME` turns it on.

**Talking point:** dbt version is pinned (1.10.15) because the account default is too old for the test syntax in use.

## 3. Governance: masking and row access (7 min)

This is the strongest segment. Keep it slow.

**Say:** Sensitive columns are tagged once on `BRONZE` with `PII_TYPE`. The tag propagates through dbt into `SILVER` and `GOLD`, and the masking policies are bound to the tag, so every downstream copy is protected without touching the models.

**Show in your editor:** `terraform/governance.tf`, specifically the tag, the policy and the `IS_ROLE_IN_SESSION` exemption.

**Run:**

```bash
snow sql --account "$SNOWFLAKE_ACCOUNT" --user "$SNOWFLAKE_ADMIN" \
  --authenticator SNOWFLAKE_JWT --private-key-file "$SNOWFLAKE_PV_ADMIN_KEY_PATH" \
  -f scripts/03_governance_demo.sql
```

**Walk through the output, one persona at a time:**

| Persona | Role | What they see |
|---------|------|---------------|
| Engineer | `RL_DATA_ENGINEER` | Clear text, all rows (dbt needs it to build the marts) |
| Analyst | `RL_DATA_ANALYST` | Masked email, phone, date of birth, national ID and card number; all countries |
| North America analyst | `RL_ANALYST_NA` | Masked, and only North American rows |
| EU analyst | `RL_ANALYST_EU` | Masked, and only EU rows |
| Governance admin | `RL_GOVERNANCE_ADMIN` | Policy owner |

**Notice:** it is the same SQL statement each time. Only the role changes the answer.

**Two design points that impress technical audiences:**

1. Masking follows the data through tags. Row access policies do not propagate, so a dbt post-hook on `fct_transactions` re-attaches the policy after every build.
2. The script starts with `USE SECONDARY ROLES NONE`. Without it the engineer role leaks in through secondary roles and everyone sees clear text. If someone asks "why not just test as the analyst?", this is why.

## 4. FinOps (6 min)

**Say:** Cost control is built in, not bolted on.

**Show in your editor:** `terraform/finops.tf`.

- One resource monitor per warehouse (dbt 8 credits, analytics 8, ingestion 2, security 2) plus an account monitor at 25 credits.
- Triggers: notify at 50, 75 and 90 percent, suspend at 100, suspend immediately at 110.
- Query tags (`dbt_fintech_local`, `dbt_fintech_native`) and cost views in `GOV`: `V_CREDITS_DAILY`, `V_CREDITS_MONTH_TO_DATE`, `V_QUERY_COST_BY_TAG`.

**Run the multi-cluster demo** (about 3 minutes, roughly 1 credit):

```bash
scripts/04_multicluster_demo.sh
```

**Say while it runs:** 20 heavy concurrent queries as an analyst. The warehouse saturates, queries queue, and Snowflake starts extra clusters. When the load ends they shut down again.

**Notice:** the script prints the clusters each query actually ran on (from query history). Use that as the proof.

**Be upfront about one limit:** the credit cost views read `ACCOUNT_USAGE`, which lags by hours. Do not promise to show that run's credits live. Show the views' structure and say they populate within hours.

## 5. Resilience (7 min)

**Say:** Three tools: Time Travel (look back), UNDROP (bring back), zero-copy clone (branch for free).

**Run the table-level demo** (as the engineer):

```bash
snow sql -c fintech_dbt -f scripts/05_resilience_demo.sql
```

Narrate the sections:

1. **Time Travel.** A scratch table loses all HIGH-risk customers and gets its scores zeroed. Query it `AT` a timestamp and `BEFORE` the delete statement to see the original, then restore with a clone.
2. **UNDROP.** Drop the table, show it is gone, `UNDROP TABLE`, rows are back.
3. **Clone of a real table.** Clone the 100k-row `FCT_TRANSACTIONS`, update the clone, and show the source is unchanged.

**Run the database-level demo** (needs the admin user):

```bash
snow sql -x --account "$SNOWFLAKE_ACCOUNT" --user "$SNOWFLAKE_ADMIN" \
  --authenticator SNOWFLAKE_JWT --private-key-file "$SNOWFLAKE_PV_ADMIN_KEY_PATH" \
  -f scripts/05b_database_clone_demo.sql
```

**Notice, and say out loud:**

- The whole production database was cloned from 10 minutes ago in seconds.
- The clone owns **0 bytes** against about 10.7 MB for production. That is the zero-copy proof.
- `UNDROP SCHEMA` and `UNDROP DATABASE` both work.

**Dev refresh (optional, 1 minute):**

```bash
snow sql -c fintech_dbt -f scripts/06_refresh_dev_clone.sql
```

**Say:** `FINTECH_DEV` is refreshed table by table with clones. A database-level `CREATE OR REPLACE DATABASE ... CLONE` would destroy and recreate it, which breaks Terraform state. Marts are permanent tables (`+transient: false`), which is also why they have 7-day Time Travel and can be cloned.

## 6. GenAI and the Streamlit fraud app (7 min)

**Say:** Everything so far protects the data. Now we put an AI layer and an app on the same governed tables: no extract, no second copy, no external AI service.

**If AI functions are unavailable on this account** (they can be restricted on trial accounts): run everything except the AI buttons and the `AI_COMPLETE` and `AI_PARSE_DOCUMENT` steps, walk through those parts of the scripts as code, and say plainly that they did not run. The semantic view, the app's rule-based evidence and, once the policy chunks exist, the Cortex Search retrieval (which uses no LLM) work either way.

### 6a. Semantic layer and Cortex Analyst (2.5 min)

**Show in your editor:** the YAML in `scripts/07_cortex_semantic_setup.sql`.

- Three tables: transactions, customers, and the pre-aggregated risk summary, joined on `customer_id`.
- Business language, not column names: "revenue" and "net revenue" map to `total_volume`; "high risk customers" maps to `elevated_risk_count`.
- Metrics defined once: `fraud_rate`, `cross_border_volume`, `elevated_risk_count`. Revenue counts COMPLETED transactions only.
- PII is deliberately not in the model.

**Run (works without any AI function):**

```bash
snow sql -c fintech_dbt -q "SELECT * FROM SEMANTIC_VIEW(FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS DIMENSIONS customers.customer_segment METRICS customers.elevated_risk_count, customers.customer_count) ORDER BY elevated_risk_count DESC"
```

**Notice (verified values):** elevated-risk customers by segment: MASS_MARKET 2,508, AFFLUENT 1,119, SMALL_BUSINESS 507, PREMIUM 353. The same numbers come out of the dbt model, so the semantic layer and the marts agree.

**Show in Snowsight:** AI & ML, then Cortex Analyst (menu labels change between releases; search for "Cortex Analyst" or "Snowflake Intelligence" if it moved). Pick `FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS` and ask:

1. "What is the fraud rate by merchant category?" (UTILITIES and GROCERY should lead, at about 1.1 percent.)
2. "How many elevated risk customers are in each segment?"
3. "What is the cross-border volume?"

**Say:** Cortex Analyst shows the SQL it generated. That SQL runs as the person asking, so masking and row access still apply.

**Not verified here:** the Cortex Analyst chat itself has not been run. Rehearse these three questions before presenting.

### 6b. Policy RAG: PDF to Cortex Search (3 min)

**Say:** Not everything a fraud analyst needs is in a table. The rules live in a PDF. We keep that PDF in Snowflake too and make it searchable, with no external vector database and no copy of the document leaving the platform.

**Show in your editor:** `scripts/08_rag_cortex_search_setup.sql`, top to bottom, in five steps:

1. **Stage:** `POLICY_DOCS_STAGE` with a directory table and server-side encryption. `PUT` uploads `data/policies/fintech_fraud_compliance_policy_2026.pdf` (a fictional, 4-page "Global Fintech Fraud Detection & Escalation Policy (v2026.1)" generated by `scripts/generate_policy_pdf.py`).
2. **Parse:** `AI_PARSE_DOCUMENT` in `LAYOUT` mode returns the text with headings and tables as markdown. Mention that the design called for `SNOWFLAKE.CORTEX.PARSE_DOCUMENT`, which new accounts are blocked from; `AI_PARSE_DOCUMENT` is its replacement.
3. **Chunk:** `SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER` with the `markdown` format, 600 characters and 100 overlap, gives 17 chunks in `POLICY_CHUNKS`, mostly one to three clauses each.
4. **Index:** `CREATE CORTEX SEARCH SERVICE FRAUD_POLICY_SEARCH_SERVICE`, hybrid vector plus keyword search on `chunk_text`, target lag 1 day, built on `WH_ANALYTICS_L`.
5. **Query:** `SNOWFLAKE.CORTEX.SEARCH_PREVIEW`, the part that needs no LLM.

**Run (retrieval only, no LLM):**

```bash
snow sql -c fintech_dbt -q "SELECT r.value:chunk_id::STRING AS chunk_id, r.value:\"@scores\":cosine_similarity::FLOAT AS cosine_similarity, LEFT(r.value:chunk_text::STRING, 110) AS chunk_text FROM TABLE(FLATTEN(PARSE_JSON(SNOWFLAKE.CORTEX.SEARCH_PREVIEW('FINTECH_PROD.GOLD.FRAUD_POLICY_SEARCH_SERVICE', '{\"query\": \"is step-up authentication required for a 7,000 dollar payment\", \"columns\": [\"chunk_id\", \"chunk_text\"], \"limit\": 3}'))['results'])) r"
```

**Notice (verified in a scratch copy of the pipeline):** the top hit is the Step-Up Authentication chunk (about 0.63), which holds clause 4.1: every transaction above USD 5,000 needs step-up, for every segment. The question never says "clause" or "mandatory": the match is semantic. Scores are cosine similarity only; the service ranks with a hybrid of vector and keyword signals, so the order is not always by that score.

**Say:** Each hit carries the chunk id and the clause number, so an answer can be traced back to the PDF.

### 6c. The Streamlit app (3.5 min)

**Show in Snowsight:** Projects, then Streamlit, then "Fraud Detection & Risk Investigation" (`FINTECH_PROD.GOLD.FRAUD_DETECTION_APP`).

1. **KPI cards.** With default filters: total volume $5,360,378, flagged fraud rate 0.98 percent, 2,421 cross-border high-risk transactions.
2. **Filters.** Set Region to North America only. Expect about $4,964,896, 0.54 percent and 475. Mention risk rating, country, merchant category and date range as the other filters.
3. **Suspicious transactions table.** Elevated-risk customers or high amounts, top 500 by amount. Point at the card numbers: they show as `************4948`, masked.
4. **Investigate.** Click the first row (about $7,143, a Mexico transaction by a US customer). The Evidence panel lists the factors: 12.4 times the customer's average, cross-border, already flagged, customer rated HIGH.
5. **Retrieved Policy Clauses (RAG).** Under the evidence, the expander lists the policy chunks that apply to this transaction, each with its chunk id, a cosine similarity score and the facet it matched on. The app runs one search per facet (transaction limits, step-up authentication, merchant category, plus KYC, risk rating or card freeze when they apply) and merges the results, because one long query tends to be dominated by a single facet. For this $7,143 MASS_MARKET transaction expect the Step-Up Authentication chunk (clause 4.1, over USD 5,000), the single-transaction limits chunk (clause 3.1) and the anomaly-versus-average clause (6.5). Be honest about the weaker hits: for this transaction the card-freeze search also returns the "Replacement card" clause, which is a loose match.
6. **AI Fraud Investigator.** Click "Explain with AI". The model writes three bullets and a next step from the behavioural facts and the retrieved clauses, and is told to cite clause numbers. Verified in a scratch copy as the app's owner role: the answer cited clauses 6.5, 3.1, 4.1 and 4.2. Use the model dropdown in the sidebar to switch models. No names or card numbers are sent. If AI functions are restricted on the account, the app shows the real error and keeps the evidence and the retrieved clauses; say so instead of working around it.

### 6d. RBAC and masking inside the app (1 min), the honest version

**Say:** Look at the banner at the top: the app runs with its owner's rights, as role `RL_STREAMLIT_APP`.

- In Streamlit in Snowflake's default runtime, `CURRENT_ROLE()` inside the app is the owner, not the person looking. Policies that key off the viewing role cannot tell viewers apart.
- So the owner is a masked-only role: it inherits the analyst role and is not exempt from any policy. Nobody can get clear-text PII through this app, whoever opens it. We tested the same app code as the engineer role and it shows clear card numbers, which is exactly what we avoid.
- **The trade-off, say it before you are asked:** every viewer sees the same data (all regions, masked). A regional analyst who opens this app sees all regions. Per-persona filtering is shown in segment 3.
- **The path to per-viewer access:** restricted caller's rights, which need the container runtime. That is the next step, not something this app does today.
- The policy search has the same property: the app queries the service as its owner role, so every viewer retrieves the same policy text. That is fine for a company-wide policy document, but not for a document that differs by audience.

**Optional live proof (if you pre-granted the roles):** in a Snowsight worksheet, switch to `RL_ANALYST_NA` and run `SELECT transaction_country, COUNT(*) FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS GROUP BY 1;`. Only CA, MX and US come back. Run it as `RL_DATA_ANALYST` and all eleven countries appear.

---

## 7. Wrap-up (2 min)

Four takeaways:

1. **One platform.** Ingest, transform, schedule, govern, monitor, recover and apply AI, all in Snowflake.
2. **Governed by default.** Tags, masking and row access follow the data, and are enforced by role, not by convention.
3. **Reproducible.** Foundation is Terraform, transformations are dbt in Git, and nothing sensitive is in the repo.
4. **AI where the data lives.** A semantic layer and an app sit on the same governed tables: no copies, and the policies still apply.

---

## Likely questions

| Question | Answer |
|----------|--------|
| Why not an external orchestrator? | Native tasks plus a dbt project object cover the need, with no extra infrastructure, identity or network surface. |
| What about secrets? | Key-pair auth only. Private keys live outside the repo; everything sensitive comes from environment variables. The Git integration points at a public repo and needs no secret. |
| How is production protected from the demo? | Demos run on throwaway objects (`OPS` scratch tables, a temporary `FINTECH_CLONE_DEMO` database that is dropped at the end). Production tables are only read. |
| Cost of the demo? | Governance demo is a fraction of a credit. Multicluster is roughly 1 credit, with a 120 s statement timeout and monitors as the backstop. |
| Is the daily schedule on? | No, deliberately. One `ALTER TASK OPS.TASK_DBT_RUN RESUME;` as `RL_DATA_ENGINEER` enables it. |
| Why does the analyst see masked data but the engineer does not? | Engineers need clear text to build the marts. The policies exempt the engineer role explicitly because it inherits the analyst role. |
| Does the Streamlit app enforce each user's access? | No. It runs with its owner's rights as a masked-only role, so every viewer sees the same masked data. Per-viewer enforcement needs restricted caller's rights on the container runtime. |
| Does the app use the legacy `SNOWFLAKE.CORTEX.COMPLETE`? | No. New accounts are blocked from legacy `SNOWFLAKE.CORTEX.*` functions; the app and scripts use `AI_COMPLETE`. |
| Why `AI_PARSE_DOCUMENT` and not `SNOWFLAKE.CORTEX.PARSE_DOCUMENT`? | New accounts are blocked from the legacy `SNOWFLAKE.CORTEX.*` functions, and `PARSE_DOCUMENT` is one of them. `AI_PARSE_DOCUMENT` is the replacement and supports the same `LAYOUT` mode. |
| Do you need a separate vector database for RAG? | No. Cortex Search indexes the chunk table inside Snowflake, refreshes with a target lag, and is governed by the same roles. The PDF, the chunks and the index all stay in the account. |
| How do you know the answer comes from the policy? | The prompt contains only the retrieved clauses and says to cite clause numbers; the app shows the same chunks next to the answer. It reduces, but does not remove, the chance of an unsupported statement, which is why the output is labelled decision support. |
| Can the AI see customer PII? | No. The prompt carries behavioural facts only: amounts, countries, risk rating, KYC status. Names, card numbers and contact details are never sent. |
| Why a semantic view and not a YAML file on a stage? | Snowflake recommends semantic views for new work: access control is schema-level and there is no file to manage. |

## Honest caveats to mention if relevant

- `SVC_ADMIN` holds `ACCOUNTADMIN` for bootstrap. For a real deployment, drop or restrict that grant after the build.
- Resource monitor emails go to account admins only until `finops_notify_users` is set.
- `ACCOUNT_USAGE` views lag by hours, so cost data is not instant.
- The local virtual environment uses Python 3.9. An upgrade to 3.10 or later is advisable.
- AI functions can be restricted on trial accounts. On this account `AI_COMPLETE` and `AI_PARSE_DOCUMENT` worked when tested on 2026-12-04, so the AI explanation and the PDF parsing have run, but availability is the account's, not the repository's: recheck before presenting.
- The policy PDF is synthetic and fictional. Its thresholds were written to match the mock data and are not real company policy.
- Retrieval quality is only as good as the chunks and the questions: one combined query missed the step-up clause in testing, which is why the app searches per facet. Scores are cosine similarity and do not fully determine the ranking.
- The RAG pipeline (script 08, the search-service grants and the app's policy panel) was verified in a scratch schema as the app's owner role. The production `FRAUD_POLICY_SEARCH_SERVICE` is created by `make rag-setup` after `make tf-apply`; rehearse it once.
- The Streamlit app's owner's-rights model means a regional analyst who can open the app sees every region, masked.
- `streamlit=1.51.0` in `streamlit/environment.yml` was a supported version in Snowflake's November 2025 release notes; check the version picker in Snowsight if the app will not start.
- The Cortex Analyst chat has not been run by anyone yet, and the new policy RAG pieces have not run against the production `GOLD` schema. Rehearse segment 6 once before presenting.

## If something goes wrong live

| Symptom | Fix |
|---------|-----|
| JWT token invalid | Key not registered for that user. Re-check `ALTER USER ... SET RSA_PUBLIC_KEY`. |
| Analyst sees clear text | Secondary roles are on. Run `USE SECONDARY ROLES NONE;`. |
| Warehouse suspended mid-demo | Expected. It resumes automatically on the next query, with a short delay. |
| Multicluster shows one cluster | Raise the load: `scripts/04_multicluster_demo.sh 30 6`. |
| Any demo script leaves clutter | The scripts clean up after themselves. Re-running them is safe. |
| App says "No transactions are visible to role RL_STREAMLIT_APP" | The region mapping row is missing. Run `make tf-apply` (resource `region_access_streamlit`) and reload. |
| "Explain with AI" shows "not available for trial accounts" | AI functions are restricted on this account. Use the evidence panel and the retrieved clauses, and say AI output was not run. |
| "Explain with AI" shows a model error | Pick another model in the sidebar dropdown, or choose "Other" and type a model your region supports. |
| The expander says "Policy search is not available" | The search service is missing or the app role cannot use it. Run `make tf-apply` (USAGE on the service), then `make rag-setup`, then reload. Check `SHOW CORTEX SEARCH SERVICES IN SCHEMA FINTECH_PROD.GOLD;`. |
| `make rag-setup` fails at `CREATE CORTEX SEARCH SERVICE` with insufficient privileges | `RL_DATA_ENGINEER` lacks `CREATE CORTEX SEARCH SERVICE` on `GOLD`. Run `make tf-apply`. |
| `make rag-setup` cannot find the PDF to `PUT` | Run it from the repository root: the path in the script is relative. |
| "Warehouse cannot be resumed because resource monitor ... has exceeded its quota" | The monitor did its job: the credits for the month are used (the multicluster demo is the big spender). Check `SHOW RESOURCE MONITORS;`, raise the quota in `terraform/finops.tf` (`warehouse_credit_quotas`) and run `make tf-apply`. If Terraform cannot connect because the warehouse is blocked, run `ALTER RESOURCE MONITOR RM_WH_ANALYTICS_L SET CREDIT_QUOTA = <n>;` as `ACCOUNTADMIN` first, with the same value as in the code. Keep the account monitor `RM_ACCOUNT` in mind: it caps everything. |
| The search service exists but returns nothing | The first index build is still running. Wait until `indexing_state` is `ACTIVE`, and make sure `POLICY_CHUNKS` has rows. |
| App will not start or shows a package error | Wrong Streamlit version in `streamlit/environment.yml`. Pick a version listed in Snowsight, then `make streamlit-deploy`. |
| `GRANT` on the semantic view fails with "Not authorized in a managed access schema" | Do not grant from a script: only the schema owner can. Run `make tf-apply`; `terraform/roles.tf` grants analysts `SELECT` on semantic views. |
| App opens blank or the files are missing | Run `make streamlit-deploy` to upload the app files to the stage. |
| `terraform plan` fails connecting as `RL_STREAMLIT_APP` | First run only: `make tf-streamlit-bootstrap-plan` and `make tf-streamlit-bootstrap-apply`, then `make tf-apply`. |
