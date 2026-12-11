# Snowflake demo: presenter script

A Snowsight-first runbook for an audience that already knows Snowflake. About 43 minutes plus Q&A. The deep part (about 31 minutes) is the GenAI architecture: semantic layer, RAG over a PDF, and the Streamlit app. Everything is run from **Snowsight worksheets** that you leave open in order. There is no terminal in the talk.

What is skipped on purpose: create, drop and undrop, clones, Time Travel, multi-cluster, Terraform and FinOps. If someone asks, they are covered in `docs/DEMO_GUIDE.md`.

## How to use this

1. Open Snowsight (Workspaces, or Projects > Worksheets) and create **one worksheet per file** in `demo/worksheets/`, named like the files. Paste each file in. Keep them as tabs in this order: `00`, `01`, `10`, `20`, `30`, `40`, `50`, `60`.
2. Each file is split into cells marked `-- ▶ CELL n.n`. To run a cell, put the cursor inside the statement and press Cmd+Enter (Ctrl+Enter on Windows). Do not use Run All: some cells are labs you may want to skip.
3. In each section below, **Say** is what you say, **Do** is which cell to run, **Notice** is what the audience should see, and **Lab** is the optional hands-on part. You can run a lab yourself, or hand the cell to the audience.
4. Have two more tabs open: the architecture diagram (`docs/architecture.png`) and the Workspace with the repo files you will show (`dbt_project/models/marts/dim_customers.sql`, `scripts/07_cortex_semantic_setup.sql`, `streamlit/fraud_detection_app.py`).

The audience-facing story, in one sentence: **"The AI layer is not a second system. It is the same governed tables, the same roles and the same SQL, with a semantic view, a search service and an app on top."**

## Run of show

| # | Segment | Min | Worksheet | Proof point |
|---|---|---|---|---|
| 0 | Orientation on the architecture | 3 | diagram | Where the AI layer sits |
| 1 | dbt inside Snowflake (tell and show) | 4 | `10` | Project object, task graph, the hidden rule |
| 2 | Governance first (tell, one demo) | 3 | `20` | Same SQL, different role |
| 3 | Semantic layer and Cortex Analyst | 6 | `30` | 2,508 vs 2,171, from one definition |
| 4 | RAG pipeline: PDF to search index | 10 | `40` | Parse, chunk, index, all SQL |
| 5 | Retrieval and grounded generation | 8 | `50` | Citations, per-facet search, abstention |
| 6 | The Streamlit app | 7 | `60` + app | The app is the same SQL as one owner role |
| 7 | Wrap-up | 2 | | Four takeaways |

## Before every dry run and before you go on stage: `01_predemo_reset_and_check.sql`

`00_preflight.sql` is the one-time setup. **`01_predemo_reset_and_check.sql` is the one you run every time**, before each dry run and again 10 minutes before the real talk. It is safe to repeat. It takes about 2 minutes and about 0.2 credits.

| Cell | What it does |
|---|---|
| 1.1 | Gives your Snowsight user the demo roles (idempotent). Needs `ACCOUNTADMIN`. |
| 1.2 | Cleans up: drops the lab's temporary table, clears the `$model` variable, makes sure the dbt schedule is suspended, removes old `LAB_TMP_*` scratch objects. It never drops a table, schema or database. |
| 1.3 | **The scoreboard.** One statement, about 15 seconds: credits left on each resource monitor, AI works, search service `ACTIVE`, search finds the step-up clause, PDF on the stage, 17 chunks, 100,000 transactions, the talk's numbers (2,508 and 2,171), semantic view answers, app and its code exist, dbt project exists, dbt schedule off. Every row must be `PASS`. `WARN` means a number in the talk is out of date. |
| 1.4 | Persona smoke test: the analyst sees a masked email, the North America analyst sees 3 countries. |
| 1.5 | Lists leftovers it will not delete (a clone database from the old resilience demo), with the `DROP` commented out. |
| 1.6 | **Run last.** Suspends all warehouses, so the audience sees them resume. |

**Go if:** every row in 1.3 is `PASS` and both rows in 1.4 start with `PASS`.

**If a row fails**, the detail column says what is wrong. The usual causes: a resource monitor is out of credits (the thresholds assume one dry run plus the talk: raise the quota as in "If something goes wrong live"), the search service is still building (wait, then rerun 1.3), or AI functions are restricted today.

**Also by hand:**

- [ ] Open the Streamlit app once and click a row, so the first load is warm and cell 6.3 has something to show.
- [ ] Open the architecture diagram and the repo files in the Workspace (see above).
- [ ] After a dry run, run 1.2 again (and 1.6 last), so you start the real talk clean.

**Between runs during the talk:** every cell in `10` to `60` can be rerun. They only read data or create a temporary table, which `CREATE OR REPLACE` handles. The one thing to avoid mid-talk is `EXECUTE TASK` (cell 1.5 in `10`): it rebuilds the marts and takes a minute or two.

---

## 0. Orientation on the architecture (3 min)

**Show:** `docs/architecture.png`. Point at the orange boxes on the right and at the dashed box at the bottom.

**Say:**

> "You know the platform pieces, so I will not walk through them. Everything on this slide runs inside one Snowflake account, with no external ETL and no external orchestrator. Terraform builds the foundation, dbt runs here as a native object and is scheduled by tasks, and governance is enforced on every read.
>
> Today I want to spend the time on the orange parts: how an AI layer sits on those same governed tables. There are three pieces. A **semantic view** so a question about business terms means one thing everywhere. A **search service** over a PDF that holds the rules, so the model can quote policy instead of guessing. And a **Streamlit app** that puts both next to the data for a fraud investigator. The model is the last step, not the first.
>
> I will show you the code for all of it, in SQL, in worksheets."

**Say (one line, then move on):** "Terraform, FinOps and recovery are in the repo and the docs. I am not going to demo them today."

---

## 1. dbt inside Snowflake (4 min), `10_dbt_inside_snowflake.sql`

Keep this short: it is a plus feature, not the main act. You also plant a seed for segment 3.

**Say:**

> "dbt runs here as a native project object. The code lives in Git, Snowflake pulls it, and a two-task graph runs it, then tests it. No laptop, no CI runner."

**Do:**

- Cell 1.1: `SHOW DBT PROJECTS`. One object, `FINTECH_DBT`.
- Cell 1.2: `SHOW TASKS`. `TASK_DBT_RUN` has a schedule, `TASK_DBT_TEST` runs `AFTER` it. The schedule is defined and suspended on purpose.
- Cell 1.3: recent task executions. (Uses `ACCOUNT_USAGE`, which lags. If it is empty, say the history is outside the window and skip.)
- Cell 1.4, **the task graph as data**: `TASK_DEPENDENTS` returns one row per task, with a `predecessors` column. That column is the arrows of the DAG.
- Cell 1.5, optional: `EXECUTE TASK` (uncomment the line). About 25 seconds for the 6 models. Only if you rehearsed it.
- Cell 1.6: **watch it run.** Rerun it every few seconds: `SCHEDULED`, `EXECUTING`, `SUCCEEDED`.
- Cell 1.7: **what dbt did.** First the execution history as a table (command, args, state, warehouse, dbt version), then the log lines of that run: `1 of 6 OK created sql view model SILVER.stg_customers`, and so on. Run it **before** cell 1.8, or it shows the test log.
- Cell 1.8: **the 24 tests.** `EXECUTE DBT PROJECT ... ARGS = 'test --target prod'`, about 15 to 20 seconds, read-only. Run cell 1.7 again afterwards to list the 24 `PASS` lines.
- Cell 1.9: `last_altered` on the 6 models, proof they were rebuilt just now.
- Cell 1.10: **the DAG, from Snowflake's lineage.** `SNOWFLAKE.CORE.GET_LINEAGE` returns the edges (`STG_CUSTOMERS` and `STG_TRANSACTIONS` into `DIM_CUSTOMERS`) and records which task built it.

**Two honest points about the task graph.** First, with the child task suspended, `EXECUTE TASK` runs only `TASK_DBT_RUN`: in the 11 December check the task history showed one run and no test task. That is why the tests are a separate cell (1.8). If you want the real chain, resume `TASK_DBT_TEST` before the run and suspend it again after: cell 1.2 of `01` suspends it, and the scoreboard fails if it is left running. Second, cell 1.10 is a lineage view of the tables, not a view of the dbt project's own graph.

**The DAG as a picture, in the UI** (menu names change between releases, and I have not opened these in Snowsight, so look at them in your dry run): in Snowsight, open the task in Catalog (Database Explorer) or under Monitoring, Task History, where a task graph view exists, and open `DIM_CUSTOMERS` and look for its Lineage tab (lineage needs Enterprise edition or higher). The dbt project in a Workspace is the other place to look for model lineage.

**Say, then run cell 1.11 and open `dim_customers.sql` in the Workspace:**

> "Remember this one line. A customer is elevated risk if the rating is HIGH **or** if they have any fraud-flagged transaction. That rule exists in exactly one place: this dbt model. We will see what happens to it in a few minutes."

**Notice:** cell 1.11 returns the elevated-risk customers by segment. Remember the first two rows: MASS_MARKET 2,508 and AFFLUENT 1,119 (the others are SMALL_BUSINESS 507 and PREMIUM 353).

**If asked:** the dbt version is pinned (1.10.15) because the account default (1.9.4) rejects the test syntax in use.

---

## 2. Governance first (3 min), `20_governance_before_ai.sql`

**Say:**

> "Before any AI: every consumer of this data, human or model, goes through the same policies. Sensitive columns are tagged once on BRONZE, the tag follows the data into SILVER and GOLD, and the masking policy is bound to the tag."

**Do:**

1. Run the first line, `USE SECONDARY ROLES NONE`, and say why: "Snowsight turns secondary roles on by default. Without this line, the engineer role leaks into the analyst session and everyone sees clear text."
2. Cell 2.1 as the engineer: email and national ID in clear text.
3. Cell 2.2 as the analyst: the **same statement**, masked.
4. Cell 2.3 as the North America analyst: only CA, MX and US rows.
5. Cell 2.4: back to the engineer.

**Notice:** same SQL, only the role changed. This is why the app in segment 6 can be safe: it will run as a masked-only role.

---

## 3. Semantic layer and Cortex Analyst (6 min), `30_semantic_layer.sql`

**Say:**

> "A model that sees only raw tables has to guess what 'revenue' or 'elevated risk' means. A semantic view says it once: dimensions, metrics, synonyms, and filters like 'revenue counts completed transactions only'. PII columns are deliberately not in it."

**Show in the Workspace:** the YAML in `scripts/07_cortex_semantic_setup.sql`: three tables, business-language names, `fraud_rate`, `cross_border_volume`, `elevated_risk_count`.

**Do:**

- Cell 3.1: `SHOW SEMANTIC DIMENSIONS` and `METRICS`. This is the contract.
- Cell 3.2: ask the view for fraud rate by merchant category, in plain SQL, with no join and no `CASE`.

**The trap, the part to slow down for:**

- Cell 3.3: "Someone who has not read the dbt model writes elevated-risk customers as `risk_rating = 'HIGH'`." Counts come back lower: expect AFFLUENT 979, MASS_MARKET 2,171, PREMIUM 307, SMALL_BUSINESS 453.
- Cell 3.4: the same question through the semantic view. Expect AFFLUENT 1,119, MASS_MARKET 2,508, PREMIUM 353, SMALL_BUSINESS 507.

**Say:**

> "The naive query is 10 to 13 percent low in every segment. I tested this with live agents last week: given only raw tables, both of them returned the HIGH-only number, said it was an approximation, and shipped it anyway. With the rule in a table comment they got it exactly right. The semantic view is the durable version of that comment: the rule is part of the metric, so SQL, Cortex Analyst and an app all return the same number."

**Cell 3.5 (UI):** AI & ML, then Cortex Analyst (or Snowflake Intelligence; menu names change), pick `FINTECH_PROD.GOLD.FINTECH_RISK_ANALYTICS`, and ask:

1. "What is the fraud rate by merchant category?"
2. "How many elevated risk customers are in each segment?"
3. "What is the cross-border volume?"

Click the SQL on the answer: it is the same `SEMANTIC_VIEW` query, and it runs as the person asking, so masking still applies.

**Say if the chat misbehaves:** "The generated SQL is what matters. Here it is in the worksheet."

**Lab (audience):** change `METRICS` in cell 3.2 to `transactions.cross_border_volume` and the dimension to `transactions.channel`.

---

## 4. RAG pipeline: PDF to search index (10 min), `40_rag_pipeline.sql`

This is the core. Go slowly, and keep the diagram's dashed box in mind: **stage, parse, chunk, search service**.

**Say:**

> "Not everything an analyst needs is in a table. The rules live in a PDF. I want the model to quote the policy and I do not want a second system: no vector database, no document service, no copy of the file leaving the account. Four steps, all SQL."

**Do:**

- **Cell 4.1, the stage.** `DIRECTORY` over `POLICY_DOCS_STAGE`: one 8 KB PDF, a fictional four-page fraud policy. "To upload live you would use the Snowsight stage UI. `PUT` does not run in a worksheet, and the file is already there." (Show the UI path if you want the audience to see an upload: Catalog, FINTECH_PROD, GOLD, Stages, `POLICY_DOCS_STAGE`, + Files.)
- **Cell 4.2, parse.** `AI_PARSE_DOCUMENT` in `LAYOUT` mode returns the text with headings and tables as markdown. Show the preview. It takes about 30 seconds on a cold run and about 7 seconds when warm: run the dry run so the demo is warm, and talk through the step while it runs. The cell also strips the running page header and footer, as the production script does. Say: "One function call. It replaces the OCR service you would otherwise run." (Footnote, only if asked: the older `SNOWFLAKE.CORTEX.PARSE_DOCUMENT` is blocked on new accounts, and `AI_PARSE_DOCUMENT` is the replacement.) The result goes into a temporary table, so nothing is left behind.
- **Cell 4.3, chunk.** `SPLIT_TEXT_RECURSIVE_CHARACTER`, `markdown` format, 600 characters, 100 overlap. Each chunk is mostly one to three clauses, because the splitter cuts on the headings first.
- **Cell 4.4, lab.** Same text with 1,500-character chunks, then 600. Ask the room: "Which would you pick, and what does it change for retrieval?" Bigger chunks mean fewer, longer hits that dilute the match; smaller chunks mean tighter hits that can lose context. The right size depends on how the document is structured.
- **Cell 4.5.** What is actually indexed: `POLICY_CHUNKS`, 17 rows. Mention that it was loaded with `INSERT OVERWRITE` and has change tracking on, so the search service keeps following the same table.
- **Cell 4.6.** `CREATE CORTEX SEARCH SERVICE` is one statement: hybrid vector plus keyword search on `chunk_text`, target lag one day, built on `WH_ANALYTICS_L`. Show `SHOW` and `DESCRIBE`: both states are `ACTIVE`. "The index is a first-class object with grants, like a view."

**Say:**

> "That is the whole pipeline. Parse, chunk and index are three objects in the GOLD schema, governed by the same roles. When the PDF changes, you re-run the load, and the service picks it up on its next refresh."

**Honest note:** the policy is synthetic. Its thresholds were written to match the mock data, and it is not a real company policy.

---

## 5. Retrieval and grounded generation (8 min), `50_rag_retrieval_generation.sql`

**Say:**

> "Two stages, and I want to show them separately. Retrieval first, with no language model at all. Then generation, where the model is allowed to use only what was retrieved."

**Do:**

- **Cell 5.1, retrieval.** The question is "is step-up authentication required for a 7,000 dollar payment". It never says "clause" or "mandatory". Expect the Step-Up Authentication chunk first (about 0.63 cosine similarity), which holds clause 4.1: every transaction above USD 5,000. Say: "Each hit carries the chunk id, so an answer can be traced back to the PDF." Note that the service ranks with a hybrid of vector and keyword signals, so the order is not always by this one score.
- **Cell 5.2.** "Buying electronics abroad while identity verification is still pending": the wording differs from the PDF on purpose, and the match is semantic.
- **Cell 5.3 then 5.4, the lab that shaped the app.** First, one long query describing a whole transaction. Then four small questions, one per facet (limits, step-up, merchant category, risk), merged into one result (in the worksheet each facet is its own `SELECT`, because `SEARCH_PREVIEW` needs a constant query string; the app loops in Python). Say:

> "One long query tends to be dominated by one facet. In testing it missed the step-up clause. Embeddings do not know that 7,143 is above 5,000, so the app asks one small question per facet and merges the results. That is a retrieval design decision, and it is the same thing the Streamlit app does."

- **Cell 5.5, generation.** `AI_COMPLETE` with a prompt that contains only the retrieved clauses plus the question, and the instruction to cite clause numbers and say so if the clauses do not answer. Read the answer and point at the cited clauses. **Notice what it leaves out:** in the 11 December check the answer cited clauses 3.1 and 5.2 and said the transaction needs manual review, but it did not mention clause 4.1 (step-up above USD 5,000). The context came from one long query, the same weakness as cell 5.3. Use it as the bridge to the app: "this is why the app searches per facet." Models vary run to run, so check what yours says. **Lab:** change the `$model` value (for example to `claude-sonnet-4-5` or `mistral-large2`) and rerun. Model availability depends on the account's region.
- **Cell 5.6, the abstention test.** Ask something the PDF does not cover (a cryptocurrency withdrawal limit). The retrieval returns the closest chunks anyway, because search always returns something. Watch whether the model says the clauses do not answer it, or invents a rule. Say what you see, even if it is not what you hoped.

**Say:**

> "Grounding reduces unsupported statements. It does not remove them, which is why the output in the app is labelled decision support, and why it shows the retrieved clauses next to the answer."

**Not verified before the talk:** how each model behaves in cell 5.6. Rehearse it, and pick the model that behaves best for the demo.

---

## 6. The Streamlit app (7 min), `60_streamlit_under_the_hood.sql`

**Say:**

> "Now everything in one place, for a person: a fraud investigator."

**Show the app** (Projects, then Streamlit, then "Fraud Detection & Risk Investigation"), in this order:

1. **KPI cards.** Default filters: total volume about $5.36 million, flagged fraud rate 0.98 percent, 2,421 cross-border high-risk transactions.
2. **Region filter** to North America only: about $4.96 million, 0.54 percent, 475.
3. **Suspicious transactions table.** Card numbers appear masked (`************4948`).
4. **Click the first row** (about $7,143, a Mexico transaction by a US customer). The Evidence panel lists the factors: 12.4 times the customer's average, cross-border, already flagged, customer rated HIGH.
5. **Retrieved Policy Clauses (RAG).** The expander lists the chunks with chunk id, cosine similarity and the facet each matched on. Expect clause 4.1 (step-up, over USD 5,000), 3.1 (single-transaction limits) and 6.5 (anomaly versus the customer's average). Be honest about weak hits: for this transaction the card-freeze search also returns a loosely related "Replacement card" clause.
6. **Explain with AI.** Three bullets and a next step that cite clause numbers (a verified run cited 6.5, 3.1, 4.1 and 4.2). The model dropdown in the sidebar switches the model. No names or card numbers are sent.

**Then show the code, so the audience sees it is the same thing.** Open `streamlit/fraud_detection_app.py` and scroll to four functions only:

| Function | Line | What to say |
|---|---|---|
| `policy_queries` | 177 | "One search per facet, the same four questions you ran in cell 5.4." |
| `search_policy` | 207 | "One `SEARCH_PREVIEW` call through the Snowpark session. Nothing else." |
| `build_prompt` | 250 | "Behavioural facts and retrieved clauses. No names, no card numbers." |
| `ai_explain` | 278 | "One `AI_COMPLETE` call." |

**Do in the worksheet:**

- Cell 6.1: the app is an object in the schema and its code is files on a stage.
- Cell 6.2: `SHOW GRANTS TO ROLE RL_STREAMLIT_APP`. This is the role the app runs as.
- Cell 6.3: the `SEARCH_PREVIEW` and `AI_COMPLETE` statements the app sent in the last hour, as `RL_STREAMLIT_APP`. Open the app and click a row first, or this is empty. "The app is not a separate system. It is these statements."
- Cell 6.4: card numbers as the app's role: masked.

**Say the trade-off before you are asked:**

> "In the warehouse runtime, a Streamlit app runs with its owner's rights, so `CURRENT_ROLE()` is the owner, not the viewer. I made the owner a masked-only role: it inherits the analyst role and is exempt from nothing, so nobody gets clear-text PII through this app. The cost is that every viewer sees the same data, masked. A North America analyst who opens the app sees all regions. Per-viewer filtering is what the worksheet showed in segment 2. The next step is restricted caller's rights, which need the container runtime. I have not built that."

The search service has the same property: it is queried as the owner, so every viewer retrieves the same policy text. That is fine for a company-wide policy and wrong for a document that differs by audience.

---

## 7. Wrap-up (2 min)

1. **AI where the data lives.** A semantic view, a search service and an app sit on the same governed tables. No extract, no second copy, no external AI service.
2. **Meaning defined once.** The elevated-risk rule is in the semantic view, not in each person's query or each agent's guess.
3. **Retrieval is design work.** Chunk size, one search per facet and showing the retrieved clauses mattered more than the model choice.
4. **Governed by default, with known limits.** Masking and row access follow the data. The app is masked-only for everyone, and per-viewer access is the next step.

After the talk, run `90_reset.sql` to remove the role grants.

---

## Likely questions

| Question | Answer |
|---|---|
| Do you need a separate vector database? | No. Cortex Search indexes the chunk table inside Snowflake, refreshes on a target lag and is governed by the same roles. |
| How do you know the answer comes from the policy? | The prompt contains only the retrieved clauses and says to cite clause numbers. The app shows the same chunks next to the answer. This reduces unsupported statements. It does not remove them. |
| Can the model see customer PII? | No. The prompt carries behavioural facts only: amounts, countries, risk rating, KYC status. |
| Why a semantic view and not a YAML file on a stage? | Snowflake recommends semantic views for new work: access control is schema-level and there is no file to manage. |
| Does the app enforce each user's access? | No. It runs as a masked-only owner role, so every viewer sees the same masked data. Per-viewer needs restricted caller's rights on the container runtime. |
| Why `AI_COMPLETE` and not `SNOWFLAKE.CORTEX.COMPLETE`? | New accounts are blocked from the legacy `SNOWFLAKE.CORTEX.*` functions. `AI_COMPLETE` is the documented replacement. |
| Does it work if the PDF changes? | Reload the chunk table. The service picks the change up on its next refresh (target lag one day here). |
| What if the question is not in the policy? | Retrieval still returns the closest chunks. The prompt tells the model to say so. Cell 5.6 tests exactly that, and how well each model follows it varies. |
| Is the schedule on? | No. The dbt task graph's schedule is defined and suspended on purpose, so a demo account does not spend credits unattended. |

## If something goes wrong live

| Symptom | Fix |
|---|---|
| "Warehouse cannot be resumed because resource monitor ... has exceeded its quota" | The monitor did its job. Check `SHOW RESOURCE MONITORS`. Raising the quota is a change to the account: do it before the talk, in `terraform/finops.tf` plus `make tf-apply`, or with `ALTER RESOURCE MONITOR ... SET CREDIT_QUOTA` as `ACCOUNTADMIN` using the same value as the code. Also check `RM_ACCOUNT`. |
| Analyst sees clear text | Secondary roles are on. Run `USE SECONDARY ROLES NONE;`. |
| `USE ROLE RL_ANALYST_NA` says the role is not granted | Run cell 0.1 of `00_preflight.sql` as `ACCOUNTADMIN`. |
| `AI_COMPLETE` errors | AI functions are restricted, or the model is not available in your region. Switch `$model`, or present the AI cells as a code walkthrough and say they did not run. |
| `SEARCH_PREVIEW` returns nothing | The index is still building. Wait for `indexing_state` and `serving_state` to be `ACTIVE`, and check that `POLICY_CHUNKS` has rows. |
| Cell 5.4 errors on the lateral call | Run the four facet queries one at a time, as in cell 5.1. |
| Cell 6.3 is empty | Open the app, click a row and press Explain with AI, then rerun. |
| App blank or will not start | `make streamlit-deploy` uploads the files again. Check the Streamlit version picker if there is a package error. |
| Cortex Analyst chat misbehaves | Show the `SEMANTIC_VIEW` query from cell 3.2 and 3.4 instead. |

## What has and has not been checked

Checked on 2026-12-11 by running every cell of `01` to `60` read-only as the admin user (all the demo roles are granted to it), after the quota raise:

- `01`: the scoreboard returned 18 rows, all `PASS`. The persona smoke test passed (analyst sees a masked email, the North America analyst sees 3 countries). Cell 1.6 left all warehouses suspended.
- `20`: the engineer sees clear text, the analyst sees masked values (`j***@example.net`, `***-**-0107`), the North America analyst sees only its countries.
- `30`: `SHOW SEMANTIC DIMENSIONS` and `METRICS` work. The naive HIGH-only query returns MASS_MARKET 2,171 and AFFLUENT 979. The semantic view returns MASS_MARKET 2,508 and AFFLUENT 1,119.
- `40`: parse, chunk preview (17 chunks, same as the table), chunk-size lab (1,500 characters gives 6 or 7 chunks of about 1,200 to 1,350 characters, 600 gives 17 of about 470), the chunk table and the service description all run. `AI_PARSE_DOCUMENT` took about 30 seconds cold and about 7 seconds warm.
- `50`: all cells run. The step-up question returns clause 4.1 first (cosine 0.63). The grounded answer cites clauses 3.1 and 5.2 and omits 4.1, because its context comes from one long query (cell 5.3 shows the same miss: the step-up chunks 008 and 009 are not in its top 3, and the facet version in 5.4 finds them at 0.69 and 0.63). The abstention question ("cryptocurrency withdrawals") got "The policy clauses do not mention cryptocurrency withdrawals." from `llama3.1-70b`, one run.
- `60`: grants, stage listing and the app role's masked card numbers work. Cell 6.3 returned no rows because the app had not been opened in the last hour: open it first.

**Bugs found and fixed while checking:** `SEARCH_PREVIEW` needs a constant query string, so cell 5.4 is four `SELECT`s joined with `UNION ALL`, not a lateral join. Cell 4.2 now strips the page header and footer, so the preview has 17 chunks, not 18. Trailing comments after a semicolon were moved onto their own lines.

**Not checked:**

- The Cortex Analyst chat in the UI (cell 3.5).
- The Streamlit app itself: I did not open it today, so the figures quoted in segment 6 (KPI cards and the $7,143 transaction) come from the 4 December run.
- Cell 1.5 of `10` (`EXECUTE TASK`), which rebuilds the marts.
- The abstention result is one run of one model: other models may behave differently.
- Everything was run as the admin user through the Python connector, not in Snowsight itself. Snowsight's statement splitting and its default of secondary roles on can differ, which is why the sheets start with `USE SECONDARY ROLES NONE`. Rehearse once in Snowsight.
