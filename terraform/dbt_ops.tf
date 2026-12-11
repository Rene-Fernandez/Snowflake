# =====================================================================
# dbt_ops.tf
# Streamlit in Snowflake app "dbt Ops: Pipeline Board" (streamlit/dbt_ops_app.py),
# a read-only board of the native dbt project: last run, models, tests, task graph
# and the lineage DAG. It reads Snowflake metadata and never runs anything.
#
# It reuses the fraud app's owner role, RL_STREAMLIT_APP (masked-only, owner's rights;
# see streamlit.tf for what that means for viewers). That role needs a little more
# read access than the fraud app does, and nothing that can change the pipeline:
#   * USAGE on FINTECH_PROD.OPS
#   * MONITOR on the tasks (see them and their history; not run or resume them)
#   * MONITOR on the dbt project (execution history and run logs; not execute it)
#   * USAGE on WH_INGESTION_XS: the board runs on an XS warehouse, so opening it does
#     not wake WH_ANALYTICS_L (Large, 8 credits an hour)
#
# Deploy order
#   1. terraform apply (grants, stage and app object)
#   2. make dbt-ops-deploy   (uploads the app files to DBT_OPS_STAGE)
# =====================================================================

resource "snowflake_grant_privileges_to_account_role" "dbt_ops_ops_schema" {
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.streamlit_app.name
  privileges        = ["USAGE"]

  on_schema {
    schema_name = snowflake_schema.this["PROD.OPS"].fully_qualified_name
  }
}

# Existing tasks, and any task created later in OPS (the DEV copy of OPS is untouched).
resource "snowflake_grant_privileges_to_account_role" "dbt_ops_tasks_all" {
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.streamlit_app.name
  privileges        = ["MONITOR"]

  on_schema_object {
    all {
      object_type_plural = "TASKS"
      in_schema          = snowflake_schema.this["PROD.OPS"].fully_qualified_name
    }
  }
}

resource "snowflake_grant_privileges_to_account_role" "dbt_ops_tasks_future" {
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.streamlit_app.name
  privileges        = ["MONITOR"]

  on_schema_object {
    future {
      object_type_plural = "TASKS"
      in_schema          = snowflake_schema.this["PROD.OPS"].fully_qualified_name
    }
  }
}

# The provider has no resource for DBT PROJECT grants, so this is SQL. CREATE OR REPLACE DBT PROJECT
# (scripts/02_dbt_native_setup.sql) drops grants on the project: run `terraform apply -replace` on
# this resource, or re-run the GRANT, after redeploying the project.
resource "snowflake_execute" "dbt_ops_project_monitor" {
  provider = snowflake.fintech

  execute = "GRANT MONITOR ON DBT PROJECT FINTECH_PROD.OPS.FINTECH_DBT TO ROLE ${snowflake_account_role.streamlit_app.name}"
  revert  = "REVOKE MONITOR ON DBT PROJECT FINTECH_PROD.OPS.FINTECH_DBT FROM ROLE ${snowflake_account_role.streamlit_app.name}"

  depends_on = [snowflake_grant_privileges_to_account_role.dbt_ops_ops_schema]
}

resource "snowflake_grant_privileges_to_account_role" "dbt_ops_warehouse" {
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.streamlit_app.name
  privileges        = ["USAGE"]

  on_account_object {
    object_type = "WAREHOUSE"
    object_name = snowflake_warehouse.this["WH_INGESTION_XS"].name
  }
}

# ---------------------------------------------------------------------
# Stage and app, owned by RL_STREAMLIT_APP
# ---------------------------------------------------------------------
resource "snowflake_stage_internal" "dbt_ops" {
  provider = snowflake.streamlit

  database = local.gov_db
  schema   = snowflake_schema.this["PROD.GOLD"].name
  name     = "DBT_OPS_STAGE"
  comment  = "Source files of the dbt Ops Streamlit app (uploaded by make dbt-ops-deploy)."

  encryption {
    snowflake_sse {}
  }

  depends_on = [snowflake_stage_internal.streamlit]
}

resource "snowflake_streamlit" "dbt_ops" {
  provider = snowflake.streamlit

  database        = local.gov_db
  schema          = snowflake_schema.this["PROD.GOLD"].name
  name            = "DBT_OPS_APP"
  title           = "dbt Ops: Pipeline Board"
  stage           = snowflake_stage_internal.dbt_ops.fully_qualified_name
  main_file       = "dbt_ops_app.py"
  query_warehouse = "WH_INGESTION_XS"
  comment         = "Read-only board of the native dbt project (runs, models, tests, task graph, lineage). Owner's rights as RL_STREAMLIT_APP."

  depends_on = [snowflake_grant_privileges_to_account_role.dbt_ops_warehouse]
}

# Same audience as the fraud app: analysts and the roles that inherit RL_DATA_ANALYST.
resource "snowflake_grant_privileges_to_account_role" "dbt_ops_usage" {
  provider = snowflake.streamlit

  account_role_name = snowflake_account_role.data_analyst.name
  privileges        = ["USAGE"]

  on_schema_object {
    object_type = "STREAMLIT"
    object_name = snowflake_streamlit.dbt_ops.fully_qualified_name
  }
}
