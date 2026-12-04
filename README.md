# Snowflake Fintech Demo

An enterprise-grade Fintech data platform built entirely inside Snowflake: no external ETL/ELT tools or orchestrators. The data lifecycle, from ingestion to governance, runs natively, with `dbt` executing inside Snowflake. Foundational infrastructure is managed as code with Terraform.

## Scenario

A generic Fintech domain: credit card transactions, banking ledgers, customer profiles and risk analytics.

## Architecture

| Layer | Schema | Purpose |
|-------|--------|---------|
| Raw | `BRONZE` | Raw ingestion |
| Cleansed | `SILVER` | Cleansed and joined data |
| Business | `GOLD` | Business-level aggregations |
| Governance | `GOV` | Row access policies, masking policies, tags |
| Semantic | `GOLD` | Semantic view `FINTECH_RISK_ANALYTICS` for Cortex Analyst (business definitions, synonyms, metrics) |
| Policy RAG | `GOLD` | Fraud policy PDF on `POLICY_DOCS_STAGE`, parsed and chunked into `POLICY_CHUNKS`, indexed by Cortex Search service `FRAUD_POLICY_SEARCH_SERVICE` |
| App | `GOLD` | Streamlit in Snowflake app `FRAUD_DETECTION_APP`, with retrieved policy clauses and AI explanations through `AI_COMPLETE` |

```
 files ──▶ BRONZE ──dbt (native, Tasks)──▶ SILVER ──▶ GOLD ──┬──▶ Semantic view ──▶ Cortex Analyst
                                                              │     (natural-language questions)
                                                              └──▶ Streamlit in Snowflake ──▶ AI_COMPLETE
                                                                    (fraud investigation, explanations)
                                                                          ▲
 policy PDF ──▶ AI_PARSE_DOCUMENT ──▶ chunks ──▶ Cortex Search ───────────┘ (cited policy clauses, RAG)
 GOV: tags, masking and row access policies are evaluated on every read, by every consumer above
 FinOps: resource monitors on every warehouse      Resilience: Time Travel, UNDROP, zero-copy clones
```

**Databases:** `FINTECH_PROD` (production) and `FINTECH_DEV` (development).

**Warehouses**

| Warehouse | Size | Auto-suspend | Use |
|-----------|------|--------------|-----|
| `WH_INGESTION_XS` | XS | 60s | Loading raw files |
| `WH_DBT_M` | M | 60s | Heavy transformation (dbt) |
| `WH_ANALYTICS_L` | L, 1-3 clusters | 60s | BI consumption |
| `WH_SECURITY_XS` | XS | 60s | Admin and governance tasks |

**Role hierarchy**

```
RL_DATA_ANALYST -> RL_DATA_ENGINEER -> RL_SYSADMIN_FINTECH -> SYSADMIN
RL_GOVERNANCE_ADMIN ------------------> RL_SYSADMIN_FINTECH
RL_DATA_ANALYST -> RL_STREAMLIT_APP -----> RL_SYSADMIN_FINTECH
```

| Role | Responsibility |
|------|----------------|
| `RL_SYSADMIN_FINTECH` | Owns databases and warehouses |
| `RL_DATA_ENGINEER` | Read/write on Bronze, Silver, Gold; executes dbt |
| `RL_DATA_ANALYST` | Read-only on Silver and Gold, subject to masking |
| `RL_GOVERNANCE_ADMIN` | Owns policies and tags in `GOV` |
| `RL_STREAMLIT_APP` | Owns the Streamlit app. Masked-only: inherits `RL_DATA_ANALYST` and is not exempt from any policy |

**Users:** `SVC_DBT_EXEC` (dbt execution, managed by Terraform) and `SVC_ADMIN` (bootstrap admin with `ACCOUNTADMIN`, created manually and used by Terraform; not managed by it). Both are service users and authenticate with key-pair only.

## Getting started

### 1. Generate key pairs (keep private keys outside the repo)

```bash
# Repeat for each user, using a different file name
openssl genrsa 2048 | openssl pkcs8 -topk8 -inform PEM -out rsa_key.p8 -nocrypt
openssl rsa -in rsa_key.p8 -pubout -out rsa_key.pub
```

The `.gitignore` excludes `.env`, `*.p8`, `*.pem`, Terraform state and `*.tfvars`.

### 2. Configure the environment

```bash
cp .env.example .env                       # set the key path and session user
set -a; source .env; set +a
export SNOWFLAKE_PRIVATE_KEY="$(cat "$SNOWFLAKE_PRIVATE_KEY_PATH")"

cd terraform
cp terraform.tfvars.example terraform.tfvars   # paste the two public key bodies
```

Terraform runs as the bootstrap admin: `make tf-plan` authenticates as `SNOWFLAKE_ADMIN` using `SNOWFLAKE_PV_ADMIN_KEY_PATH` from `.env`. Create that user manually (key-pair, `ACCOUNTADMIN`) before the first apply. If `SVC_DBT_EXEC` already exists, import it first: `terraform import snowflake_service_user.svc_dbt_exec SVC_DBT_EXEC`.

### 3. Plan and apply

```bash
terraform init
terraform validate
terraform plan
terraform apply
```

**Bootstrap note.** The `fintech` provider alias connects as `RL_SYSADMIN_FINTECH`, which Terraform itself creates. If the first plan or apply fails with a role-not-found error, create the roles first and then apply everything:

```bash
terraform apply -target=snowflake_grant_account_role.fintech_to_sysadmin \
                -target=snowflake_grant_privileges_to_account_role.fintech_account
terraform apply
```

## What is built

| # | Phase | Where | How to see it |
|---|-------|-------|---------------|
| 1 | Foundation: roles, warehouses, databases, schemas, users | `terraform/` | `make tf-plan` |
| 2 | Mock data in `BRONZE` | `scripts/generate_mock_data.py`, `scripts/01_ingest_raw_data.sql` | row counts at the end of the script |
| 3 | dbt (staging in `SILVER`, marts in `GOLD`) running inside Snowflake on a task graph | `dbt_project/`, `terraform/ops.tf`, `scripts/02_dbt_native_setup.sql` | `EXECUTE TASK OPS.TASK_DBT_RUN` |
| 4 | Governance: tag-based masking, regional row access, demo analyst roles | `terraform/governance.tf`, `scripts/03_governance_demo.sql` | run the demo script |
| 5 | FinOps: resource monitors, cost views in `GOV`, multi-cluster scaling | `terraform/finops.tf`, `scripts/04_multicluster_demo.sh` | run the demo script |
| 6 | Resilience: Time Travel, `UNDROP`, zero-copy clones, DEV refresh | `scripts/05_resilience_demo.sql`, `scripts/05b_database_clone_demo.sql`, `scripts/06_refresh_dev_clone.sql` | run the scripts |
| 7 | GenAI: Cortex Analyst semantic view and `AI_COMPLETE` fraud summaries | `scripts/07_cortex_semantic_setup.sql`, `terraform/roles.tf` | `make cortex-setup` |
| 8 | Streamlit in Snowflake fraud detection app | `streamlit/`, `terraform/streamlit.tf` | `make streamlit-deploy`, then Snowsight > Projects > Streamlit |
| 9 | Native RAG over the fraud policy PDF: parse, chunk, Cortex Search, cited clauses in the app | `scripts/generate_policy_pdf.py`, `scripts/08_rag_cortex_search_setup.sql`, `terraform/streamlit.tf` | `make rag-setup` (after `make tf-apply`), then `make streamlit-deploy` |

Design decisions worth knowing:

- **The Streamlit app runs with its owner's rights.** In the warehouse runtime, `CURRENT_ROLE()` inside the app is the owner, not the viewer, so policies keyed to the viewing role cannot tell viewers apart. The owner is therefore `RL_STREAMLIT_APP`, a masked-only role: the app can never show clear-text PII, but every viewer sees the same data (all regions, masked), and roles that inherit `RL_DATA_ANALYST` (including the regional analysts) can open it. Per-persona access control is shown in `scripts/03_governance_demo.sql`. Per-viewer enforcement inside the app needs restricted caller's rights, which require the container runtime and are not supported by this provider version's `snowflake_streamlit` resource.
- **`AI_COMPLETE`, not `SNOWFLAKE.CORTEX.COMPLETE`.** New accounts are blocked from the legacy `SNOWFLAKE.CORTEX.*` functions. AI functions can also be restricted on trial accounts (they worked on this account when tested on 2026-12-04); where they are, the semantic view, its SQL queries and the app's rule-based evidence still work without them.
- **`AI_PARSE_DOCUMENT`, not `SNOWFLAKE.CORTEX.PARSE_DOCUMENT`.** The legacy parser is blocked on new accounts; the replacement has the same `LAYOUT` mode. Chunking (`SPLIT_TEXT_RECURSIVE_CHARACTER`) and Cortex Search need no LLM. The app searches once per risk facet of the transaction and merges the hits, because a single combined query missed the step-up clause in testing. The policy PDF is synthetic.
- **Semantic view, not a stage YAML.** Snowflake recommends semantic views for new work. PII columns are deliberately left out of the model.
- **First Streamlit apply is targeted.** The `streamlit` provider alias connects as a role Terraform creates: `make tf-streamlit-bootstrap-plan`, then `make tf-streamlit-bootstrap-apply`, then `make tf-apply`.

- **Masking follows the data.** `PII_TYPE` tags are set once on the `BRONZE` columns and propagate through dbt into `SILVER` and `GOLD`; the masking policies are bound to the tag. Row access policies do not propagate, so a dbt post-hook re-attaches the policy after every build.
- **Engineers see clear text** (dbt needs it to build the marts); analysts see masked values. Policies test the engineer role explicitly because it inherits the analyst role. Keep secondary roles off when demoing personas.
- **Marts are permanent tables** (`+transient: false`). dbt's default transient tables have 1 day of Time Travel and no Fail-safe.
- **`FINTECH_DEV` stays under Terraform.** It is refreshed with per-table zero-copy clones, never `CREATE OR REPLACE DATABASE ... CLONE`, which would break the Terraform state.
- **The dbt version is pinned in two places:** `requirements.txt` (local, 1.10.x) and `DBT_VERSION` in `scripts/02_dbt_native_setup.sql` (Snowflake, 1.10.15). The account default (1.9.4) is too old for the test syntax in use.
- **The daily task schedule is off** by default; see the end of `scripts/02_dbt_native_setup.sql` to enable it.

## Repository conventions

- All code, comments, documentation and schemas are in English.
- No secrets in the repository.

## Running against Snowflake (local machine)

The Snowflake-touching steps run in your own terminal; they cannot run from the Claude workspace.

1. Generate a key pair for `SVC_DBT_EXEC`, stored outside the repo:

   ```bash
   mkdir -p ~/.snowflake && chmod 700 ~/.snowflake
   openssl genrsa 2048 | openssl pkcs8 -topk8 -inform PEM -out ~/.snowflake/svc_dbt_exec_key.p8 -nocrypt
   chmod 600 ~/.snowflake/svc_dbt_exec_key.p8
   openssl rsa -in ~/.snowflake/svc_dbt_exec_key.p8 -pubout -out ~/.snowflake/svc_dbt_exec_key.pub
   grep -v "PUBLIC KEY" ~/.snowflake/svc_dbt_exec_key.pub | tr -d '\n'   # public key body
   ```

2. Register the public key. Preferred: set `dbt_public_key` in `terraform/terraform.tfvars` and re-apply, so Terraform stays the source of truth. Alternative: `ALTER USER SVC_DBT_EXEC SET RSA_PUBLIC_KEY = '<body>';` (this causes Terraform drift).
3. In `.env`, set `SNOWFLAKE_USER=SVC_DBT_EXEC` and `SNOWFLAKE_PRIVATE_KEY_PATH` to the `.p8` file.
4. Run:

   ```bash
   make setup    # creates .venv and installs dbt-snowflake
   make check    # preflight: .env, key permissions and location, tools
   make dbt-debug
   ```

Other targets: `make dbt-run`, `make dbt-test`, `make tf-validate`, `make tf-plan`.
