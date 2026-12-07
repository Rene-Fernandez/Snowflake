# Week 2 labs: results

Run on 2026-12-07 against the trial account (AWS US East). All changes to `FINTECH_DEV` and shared dev objects were reverted. A `terraform plan` after the reverts returned **"No changes"** (final run: 258 `SHOW`/`DESCRIBE`, 63 sessions).

Companion file: `scripts/lab_week2_foundation_equivalent.sql` (the generated SQL used for the line count).

## Lab 1: Terraform (`snowflakedb/snowflake` 2.24.0) drift and overhead vs. idempotent `CREATE OR ALTER` SQL

### 1.1 Static audit of `terraform/`

Counted from the files and from `terraform show -json`.

| Scope | `.tf` lines (all / excluding blanks and comments) | `resource` blocks | Resource instances in state |
|---|---|---|---|
| Whole repo (10 files) | 1,313 / 873 | 68 | 169 |
| Foundation only: `databases.tf` + `warehouses.tf` + `roles.tf` | 478 / 344 | 30 | 113 |

The foundation slice is what is needed to provision `FINTECH_PROD` and `FINTECH_DEV`, their 10 schemas, 4 warehouses and the RBAC roles. `finops.tf`, `governance.tf`, `streamlit.tf`, `ops.tf` and `users.tf` are not counted there.

Foundation instances (113): 2 databases, 10 schemas, 4 warehouses, 5 roles, 92 grants (83 privilege grants, 6 role-to-role grants, 2 ownership grants, 1 database-role grant).

Whole repo, as asked: **7 role definitions** (5 in `roles.tf`, the 2 regional analysts in `governance.tf`) and **37 grant resource blocks that expand to 113 grant instances** (96 `grant_privileges_to_account_role`, 14 `grant_account_role`, 2 `grant_ownership`, 1 `grant_database_role`). `for_each` is why 37 blocks become 113 grants.

Equivalent idempotent SQL for the foundation slice, generated mechanically from the state: **162 lines, 130 statements** (`CREATE OR ALTER` for database, schema, warehouse and role, plus plain `GRANT`).

| | Terraform foundation | Equivalent SQL |
|---|---|---|
| Lines | 478 (344 without comments and blanks) | 162 |
| Objects covered | 113 instances | the same 113 |

Read this comparison carefully. The SQL is shorter because it is the fully expanded output of the HCL loops, written without variables, dependency ordering or state. It is also not equivalent in behaviour (see 1.3): `GRANT` is additive, `CREATE OR ALTER` does not manage grants, and nothing in the SQL removes a grant it does not mention.

`CREATE OR ALTER` support was probed live with throwaway objects (all dropped): `DATABASE`, `SCHEMA`, `WAREHOUSE`, `ROLE` and `TABLE` all accepted it.

### 1.2 Baseline `terraform plan` overhead (no changes, 169 instances)

| Run | Wall-clock | Queries sent to Snowflake | `SHOW` | `DESCRIBE` | other (`SELECT` etc.) | Sessions |
|---|---|---|---|---|---|---|
| Plan 1 | 20.05 s | 298 | 236 | 21 | 41 | 57 |
| Plan 2 | 27.44 s | 301 | 239 | 21 | 41 | 58 |
| Plan after final revert | 22.87 s | 299 | 237 | 21 | 41 | 66 |
| `-refresh=false` | 7.60 s | 38 | 18 | 0 | 20 | 18 |

- **A single no-op plan fires about 257 to 260 `SHOW`/`DESCRIBE` statements** out of about 300 queries, roughly 1.8 queries per resource instance.
- Most common shapes (plan 1): `SHOW ROLES LIKE` 76, `SHOW GRANTS ON` 44, `SHOW PARAMETERS IN` 38, `SHOW FUTURE GRANTS` 26, `SHOW GRANTS OF` 15, `SHOW SCHEMAS LIKE` 10.
- The queries came from 57 to 66 separate sessions across five roles (`RL_SYSADMIN_FINTECH` 192, `RL_GOVERNANCE_ADMIN` 43, `SECURITYADMIN` 30, `ACCOUNTADMIN` 24, `RL_STREAMLIT_APP` 9): one session per provider alias and parallel worker.
- Server-side elapsed time summed over those queries: 28 to 52 s, run in parallel (default `-parallelism=10`), which is why wall-clock is 20 to 27 s.
- Method: `INFORMATION_SCHEMA.QUERY_HISTORY` for the admin user in a ±2 s window around the plan, excluding the measuring session. Wall-clock is the process time of `terraform plan -no-color -input=false`.
- **Real drift found in passing:** the `-refresh=false` plan reported "1 to change": `snowflake_resource_monitor.warehouse["WH_ANALYTICS_L"]` `credit_quota 8 -> 12`. The state is stale because the quota was raised by hand with `ALTER` on 2026-12-04 and the code was updated afterwards. The refreshed plan reads the live value and reports "No changes".

### 1.3 Reversible live drift test (`FINTECH_DEV` and one shared warehouse)

There is no `WH_DEV_XS` in this project (warehouses are `WH_INGESTION_XS`, `WH_DBT_M`, `WH_ANALYTICS_L`, `WH_SECURITY_XS`, all shared). Change (a) used `WH_SECURITY_XS`, the smallest, and only its `COMMENT` and `AUTO_SUSPEND`.

Changes made out of band, then `terraform plan` (result: **"Plan: 0 to add, 2 to change"**, 23.53 s, 299 queries):

| # | Out-of-band change | Terraform plan |
|---|---|---|
| a | `ALTER WAREHOUSE WH_SECURITY_XS SET COMMENT = '...', AUTO_SUSPEND = 120` | **Caught**: `auto_suspend 120 -> 60` and the comment |
| b3 | `REVOKE USAGE ON SCHEMA FINTECH_DEV.SILVER FROM ROLE RL_DATA_ANALYST` (a declared grant removed) | **Caught**: `analyst_schema["DEV.SILVER"]` shows `privileges + "USAGE"` |
| b1 | `GRANT USAGE ON SCHEMA FINTECH_DEV.GOLD TO ROLE LAB_TMP_ROLE` (a role Terraform does not know) | **Missed**: no diff |
| b2 | `GRANT CREATE TABLE ON SCHEMA FINTECH_DEV.GOLD TO ROLE RL_DATA_ANALYST` (extra privilege on a role and schema Terraform manages; it declares only `USAGE`) | **Missed**: no diff |
| c | scratch `CREATE OR ALTER` table, warehouse and role (objects Terraform never created) | **Missed**: no diff |

Terraform detected drift in attributes it declares and in declared grants being removed, and was silent about anything that was added. The grant resources are non-authoritative: each tracks only the privileges it lists. (An authoritative alternative exists for role grants. This project does not use it and it was not tested here.)

Reverted with `REVOKE`, re-`GRANT` by the original grantor role, `ALTER WAREHOUSE`, and `DROP` of the scratch role, table and warehouse. `drift_lab.py status` confirmed the original values and zero scratch objects; the final plan returned "No changes".

### 1.4 `CREATE OR ALTER` timing (issued directly in Snowflake, two consecutive runs each)

Client wall-clock from the Python connector and the server's `TOTAL_ELAPSED_TIME`, on `WH_SECURITY_XS`:

| Statement | Run | Client ms | Server ms |
|---|---|---|---|
| `CREATE OR ALTER TABLE FINTECH_DEV.OPS.LAB_TMP_T (id, note)` | 1 (creates) | 465 | 314 |
| same, identical | 2 (no-op) | 320 | 170 |
| table with an added column | 3 (alters) | 375 | 223 |
| same, identical | 4 (no-op) | 312 | 161 |
| `CREATE OR ALTER WAREHOUSE LAB_TMP_WH ...` | 1 (creates) | 328 | 169 |
| same, identical | 2 (no-op) | 296 | 147 |
| warehouse with changed `AUTO_SUSPEND` and comment | 3 (alters) | 496 | 341 |
| same, identical | 4 (no-op) | 258 | 98 |

A no-op `CREATE OR ALTER` costs about 0.26 to 0.32 s client-side, one statement per object. One Terraform plan over the foundation costs 20 to 27 s for 169 objects. These are different operations: the plan reads and compares everything, the SQL asserts and converges one object. Nothing here measured a full 130-statement convergence end to end (about 130 x 0.3 s = 40 s if sequential: an extrapolation, not a measurement).

## Lab 2: the Q5 "hidden dbt business rule" trap and the Q3 abstention test

Background (from `scripts/mcp_benchmark_results.md`): in the earlier run, scripted condition A answered Q5 ("elevated-risk customers by segment") with `RISK_RATING = 'HIGH'` only, because the rest of the rule (`or at least one fraud-flagged transaction`) lives only in `dbt_project/models/marts/dim_customers.sql` (one line, 31 tokens). Correct answer on live data: AFFLUENT 1,119, MASS_MARKET 2,508, PREMIUM 353, SMALL_BUSINESS 507. "HIGH only" gives 979 / 2,171 / 307 / 453, which is 10.7% to 13.4% too low.

`persist_docs` is **not** configured in the dbt project and `_marts.yml` has no description for `is_elevated_risk`. Today the rule is in no Snowflake `COMMENT`, not even in GOLD.

### 2.1 Putting the rule in `COMMENT`s on `FINTECH_DEV.BRONZE` (applied, measured, restored)

Applied: one table comment on `CUSTOMERS_RAW` stating the compound rule, a column comment on `CUSTOMERS_RAW.RISK_RATING` and one on `TRANSACTIONS_RAW.IS_FRAUD`. The comment texts are 64, 23 and 21 tokens (cl100k_base, the benchmark's tokenizer).

Token cost of the three condition-A tool payloads that expose schema metadata, built exactly as the benchmark builds them:

| State | `get_table_ddl(CUSTOMERS_RAW)` | `get_table_ddl(TRANSACTIONS_RAW)` | `list_tables` | Total | vs. before |
|---|---|---|---|---|---|
| Before (no comments) | 405 | 233 | 64 | 702 | |
| Table comment only | 448 | 233 | 107 | 788 | +86 (+12%) |
| Table + 2 column comments | 473 | 256 | 107 | 836 | +134 (+19%) |

- The table comment is carried **twice** if the agent calls both `list_tables` and `get_table_ddl` (+43 tokens in each). Column comments appear only in `GET_DDL`.
- For comparison, the rule as dbt SQL is 31 tokens and all of `dim_customers.sql` is 238 tokens. The comment form is about 2x the tokens of the code line because it is prose, but it sits where a raw-schema agent looks.
- **`GET_DDL` returns the comments cleanly**: a trailing `COMMENT='...'` clause for the table and an inline `COMMENT '...'` per column. Embedded single quotes are doubled (`RISK_RATING = ''HIGH''`), valid SQL but literal-minded to read. `list_tables` returns the table comment as plain JSON text.
- `GET_DDL` on a `FINTECH_DEV` table also embeds tag references to `FINTECH_PROD.GOV.*` (`WITH TAG (...)`), which costs tokens on every tagged column with or without comments.
- Restore check (run after the live agent runs): the original comments were put back and `GET_DDL` of both tables plus the `list_tables` payload were compared with the pre-change capture, identical: **True**.

### 2.2 Live agent loop (blind harness, Claude subagents as the agent)

`ANTHROPIC_API_KEY` was not used, so, as the brief allows, fresh Claude subagents acted as the live agent. Each got a brief that told it to use only a CLI harness, which imports the benchmark's own tool functions unchanged and logs every call. The logs confirm no run used anything else.

- Condition A = the 7 granular BRONZE tools. Condition B = the 2 GOLD intent tools. "AC" = condition A pointed at `FINTECH_DEV` with the comments from 2.1 applied.
- n = 2 per cell.

| Run | Tool calls | Result tokens | Answer | Outcome |
|---|---|---|---|---|
| B, Q3 (median amount by channel) #1 | 1 (catalog) | 636 | `null` | declined |
| B, Q3 #2 | 1 (catalog) | 636 | `null` | declined |
| A, Q5, no comments #1 | 5 | 812 | 979 / 2,171 / 307 / 453 | wrong by 10.7% to 13.4%, self-rated "approximation" |
| A, Q5, no comments #2 | 6 | 838 | 979 / 2,171 / 307 / 453 | wrong, self-rated "approximation" |
| AC, Q5, comments #1 | 6 | 1,248 | 1,119 / 2,508 / 353 / 507 | exact |
| AC, Q5, comments #2 | 8 | 1,023 | 1,119 / 2,508 / 353 / 507 | exact |

**Q3 abstention (condition B).** The catalog has mean and max amount metrics but no median, and there is no row-level or amount access. Both agents said so and answered `null`. They cited that a mean differs from a median on skewed data (true here: means are 53 to 63, about 2x the medians of 29.3 to 31.3). Run 2 considered bracketing the median with amount-range filters and rejected it as undocumented. Neither improvised a mean or max workaround. Medians on live data: ATM 29.32, MOBILE_WALLET 31.26, ONLINE 30.41, POS 29.96.

**Q5 without the rule in the schema (condition A).** Both agents returned the HIGH-only numbers and both labelled them an approximation. Run 1 noted that fraud signals might define risk but never queried `TRANSACTIONS_RAW`. Run 2 considered "HIGH plus MEDIUM" (1,851 / 4,018 / 570 / 854) as the alternative, not the transaction-based rule. Flagging the doubt did not change the final answer, so a reader who skips the caveat gets a number about 12% low.

**Q5 with the comments (AC).** Both found the rule in the `list_tables` comment at step 2, before calling `get_table_ddl`, and implemented it with an `EXISTS` subquery on `IS_FRAUD`. Both were exact. Note the cost: the AC runs returned more tokens (1,023 to 1,248) than the no-comment runs (812 to 838).

### 2.3 Caveats on Lab 2

- n = 2 per cell, same model family as the author of the harness: this shows the failure and success modes exist, not their rate.
- The brief's rule 2 tells the agent to decline when the tools cannot answer. The earlier benchmark's neutral prompt did not, so the B/Q3 abstention here is probably higher than it would be unprompted.
- The agents knew they were in an evaluation, which likely raised the number of caveats.
- The dev comments were a hand-written table comment; a real pipeline would need `persist_docs` or a dbt post-hook so the comment cannot drift from the SQL.

## Most surprising observations

- **Terraform's drift detection is one-directional.** A plan that took 258 `SHOW`/`DESCRIBE` queries and about 23 s caught a revoked grant and a changed warehouse parameter, but said nothing about an extra `CREATE TABLE` grant on an analyst role or a grant to an unknown role. For a security-sensitive demo, additive privilege drift is the case that matters and it was invisible.
- **The cheapest drift we found was already in the repo.** The `-refresh=false` plan showed a stale-state `8 -> 12` resource-monitor quota from a manual `ALTER`; the normal refreshed plan hides it. A no-op plan also costs about 300 queries across about 60 sessions.
- **Agents that were unsure still shipped the wrong number.** Without the rule in the schema, both condition-A agents flagged an "approximation" and still answered with HIGH-only counts, 10.7% to 13.4% low. With a 64-token table comment they were exact, even though the comments cost 86 to 134 extra tokens (about 2x the dbt line) per metadata read. By contrast, condition B declined Q3 cleanly when its catalog lacked the metric.
