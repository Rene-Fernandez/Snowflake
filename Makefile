# Convenience targets. Run from the repository root on your own machine.
# Requires a populated .env (copy .env.example) and a private key outside the repo.

SHELL := /bin/bash
LOAD_ENV = set -a; . ./.env; set +a
DBT := $(if $(wildcard .venv/bin/dbt),.venv/bin/dbt,dbt)
DBT_ARGS = --project-dir dbt_project --profiles-dir dbt_project

.PHONY: help setup check dbt-debug dbt-parse dbt-run dbt-test tf-validate tf-plan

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

tf-plan:
	$(LOAD_ENV); export SNOWFLAKE_PRIVATE_KEY="$$(cat "$$SNOWFLAKE_PRIVATE_KEY_PATH")"; cd terraform && terraform init && terraform plan
