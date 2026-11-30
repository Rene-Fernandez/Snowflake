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
```

| Role | Responsibility |
|------|----------------|
| `RL_SYSADMIN_FINTECH` | Owns databases and warehouses |
| `RL_DATA_ENGINEER` | Read/write on Bronze, Silver, Gold; executes dbt |
| `RL_DATA_ANALYST` | Read-only on Silver and Gold, subject to masking |
| `RL_GOVERNANCE_ADMIN` | Owns policies and tags in `GOV` |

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

## Roadmap

1. Terraform foundation: roles, warehouses, databases, schemas, users
2. Mock Fintech data generation (BRONZE)
3. dbt project executed natively in Snowflake
4. Governance: masking policies, row access policies, tags (`GOV`)
5. FinOps: resource monitors, multi-cluster scaling
6. Resilience: Time Travel, Undrop, zero-copy cloning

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
