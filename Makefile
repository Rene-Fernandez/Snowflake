# Convenience targets. Run from the repository root on your own machine.
# Requires a populated .env (copy .env.example) and a private key outside the repo.

SHELL := /bin/bash
LOAD_ENV = set -a; . ./.env; set +a
DBT := $(if $(wildcard .venv/bin/dbt),.venv/bin/dbt,dbt)
DBT_ARGS = --project-dir dbt_project --profiles-dir dbt_project
PY := $(if $(wildcard .venv/bin/python),.venv/bin/python,python3)

.PHONY: help setup check dbt-debug dbt-parse dbt-run dbt-test tf-validate tf-plan tf-bootstrap-plan tf-streamlit-bootstrap-plan tf-streamlit-bootstrap-apply tf-apply streamlit-check streamlit-deploy dbt-ops-deploy cortex-setup rag-setup

help:
	@grep -E '^[a-z-]+:' Makefile | cut -d: -f1 | sed 's/^/make /'

setup:
	python3 -m venv .venv
	.venv/bin/pip install -r requirements.txt

check:
	./scripts/setup_local.sh

dbt-debug:
	$(LOAD_ENV); $(DBT) debug $(DBT_ARGS)

dbt-parse:
	$(LOAD_ENV); $(DBT) parse $(DBT_ARGS)

dbt-run:
	$(LOAD_ENV); $(DBT) run $(DBT_ARGS)

dbt-test:
	$(LOAD_ENV); $(DBT) test $(DBT_ARGS)

tf-validate:
	cd terraform && terraform init && terraform validate

# Terraform authenticates as the admin service user (SNOWFLAKE_ADMIN with
# SNOWFLAKE_PV_ADMIN_KEY_PATH); dbt keeps using SNOWFLAKE_USER (SVC_DBT_EXEC).
# Session defaults (account, warehouse, role, ...) are unset: the provider
# aliases set their own roles, and the warehouses do not exist before apply.
TF_ENV = $(LOAD_ENV); export SNOWFLAKE_USER="$$SNOWFLAKE_ADMIN" SNOWFLAKE_PRIVATE_KEY="$$(cat "$$SNOWFLAKE_PV_ADMIN_KEY_PATH")"; unset SNOWFLAKE_ACCOUNT SNOWFLAKE_WAREHOUSE SNOWFLAKE_ROLE SNOWFLAKE_DATABASE SNOWFLAKE_SCHEMA

tf-plan:
	$(TF_ENV); cd terraform && terraform init && terraform plan

# First run on an empty account: preview, then create only the roles and
# account grants that the `fintech` provider alias depends on. Apply stays manual.
tf-bootstrap-plan:
	$(TF_ENV); cd terraform && terraform init && terraform plan \
	  -target=snowflake_grant_account_role.fintech_to_sysadmin \
	  -target=snowflake_grant_privileges_to_account_role.fintech_account

# First run for the Streamlit app: the `streamlit` provider alias connects as
# RL_STREAMLIT_APP, which Terraform creates. Preview, then apply only these
# targets by hand; afterwards a normal `make tf-plan` / apply covers the rest.
STREAMLIT_BOOTSTRAP_TARGETS = \
  -target=snowflake_account_role.streamlit_app \
  -target=snowflake_grant_account_role.svc_admin_streamlit \
  -target=snowflake_grant_account_role.analyst_to_streamlit \
  -target=snowflake_grant_account_role.streamlit_to_fintech \
  -target=snowflake_grant_privileges_to_account_role.streamlit_app_gold \
  -target=snowflake_grant_privileges_to_account_role.streamlit_read_session

tf-streamlit-bootstrap-plan:
	$(TF_ENV); cd terraform && terraform init && terraform plan $(STREAMLIT_BOOTSTRAP_TARGETS)

# Interactive: terraform asks for a typed "yes" before changing anything.
tf-streamlit-bootstrap-apply:
	$(TF_ENV); cd terraform && terraform apply $(STREAMLIT_BOOTSTRAP_TARGETS)

tf-apply:
	$(TF_ENV); cd terraform && terraform init && terraform apply

# Syntax-check the Streamlit app and its environment file (no Snowflake needed).
streamlit-check:
	$(PY) -m py_compile streamlit/fraud_detection_app.py streamlit/dbt_ops_app.py
	$(PY) -c "import yaml; yaml.safe_load(open('streamlit/environment.yml')); print('environment.yml ok')"

# Upload the app files to the stage that terraform/streamlit.tf creates. Runs as
# the app owner role (RL_STREAMLIT_APP) through the admin service user.
streamlit-deploy: streamlit-check
	$(LOAD_ENV); for f in streamlit/fraud_detection_app.py streamlit/environment.yml; do \
	  snow stage copy "$$f" @FINTECH_PROD.GOLD.STREAMLIT_STAGE --overwrite -x \
	    --account "$$SNOWFLAKE_ACCOUNT" --user "$$SNOWFLAKE_ADMIN" --authenticator SNOWFLAKE_JWT \
	    --private-key-file "$$SNOWFLAKE_PV_ADMIN_KEY_PATH" --role RL_STREAMLIT_APP --warehouse WH_ANALYTICS_L || exit 1; \
	done

# Upload the dbt Ops board (terraform/dbt_ops.tf creates its stage and app object).
dbt-ops-deploy: streamlit-check
	$(LOAD_ENV); for f in streamlit/dbt_ops_app.py streamlit/environment.yml; do \
	  snow stage copy "$$f" @FINTECH_PROD.GOLD.DBT_OPS_STAGE --overwrite -x \
	    --account "$$SNOWFLAKE_ACCOUNT" --user "$$SNOWFLAKE_ADMIN" --authenticator SNOWFLAKE_JWT \
	    --private-key-file "$$SNOWFLAKE_PV_ADMIN_KEY_PATH" --role RL_STREAMLIT_APP --warehouse WH_INGESTION_XS || exit 1; \
	done

# Create the Cortex semantic view and run the sample queries (needs
# CREATE SEMANTIC VIEW for RL_DATA_ENGINEER from terraform/streamlit.tf, and a
# paid account for the AI_COMPLETE sections at the end of the script).
cortex-setup:
	snow sql -c fintech_dbt -f scripts/07_cortex_semantic_setup.sql

# RAG over the fraud policy PDF: generate the PDF, then the SQL script uploads it
# to @FINTECH_PROD.GOLD.POLICY_DOCS_STAGE (PUT), parses it (AI_PARSE_DOCUMENT),
# chunks it, and creates the Cortex Search service. Run from the repository root
# (the PUT path is relative). Run `make tf-apply` first: it grants RL_DATA_ENGINEER
# CREATE CORTEX SEARCH SERVICE and the analyst/app roles USAGE on the service.
# Then run `make streamlit-deploy` to publish the app that queries it.
rag-setup:
	$(PY) scripts/generate_policy_pdf.py
	snow sql -c fintech_dbt -f scripts/08_rag_cortex_search_setup.sql
