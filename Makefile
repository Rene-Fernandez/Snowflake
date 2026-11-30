# Convenience targets. Run from the repository root on your own machine.
# Requires a populated .env (copy .env.example) and a private key outside the repo.

SHELL := /bin/bash
LOAD_ENV = set -a; . ./.env; set +a
DBT := $(if $(wildcard .venv/bin/dbt),.venv/bin/dbt,dbt)
DBT_ARGS = --project-dir dbt_project --profiles-dir dbt_project

.PHONY: help setup check dbt-debug dbt-parse dbt-run dbt-test tf-validate tf-plan tf-bootstrap-plan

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
