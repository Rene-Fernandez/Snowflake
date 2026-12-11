# =====================================================================
# dbt_ops.tf
# Streamlit in Snowflake app "dbt Ops: Pipeline Board" (streamlit/dbt_ops_app.py):
# last run, models, tests, task graph, the lineage DAG, the source and compiled SQL of
# each model, and a button that starts the existing run task.
#
# It reuses the fraud app's owner role, RL_STREAMLIT_APP (masked-only, owner's rights;
# see streamlit.tf for what that means for viewers). That role gets:
#   * USAGE on FINTECH_PROD.OPS
#   * MONITOR on the tasks (see them and their history)
#   * OPERATE on TASK_DBT_RUN, so the board can EXECUTE TASK it. The task runs as its
#     owner (RL_DATA_ENGINEER) on WH_DBT_M with the task's own definition: the app cannot
#     change what runs. (OPERATE would also allow suspend and resume; the app never does.)
#   * MONITOR on the dbt project (execution history and run logs; not execute it)
#   * READ on the Git repository and USAGE on a plain-text file format, to show the model
#     source at the commit the live dbt project was deployed from
#   * USAGE on WH_INGESTION_XS: the board runs on an XS warehouse, so opening it does
#     not wake WH_ANALYTICS_L (Large, 8 credits an hour)
#
# Because of owner's rights, EVERY viewer of the app can press the run button. So only
# RL_DATA_ENGINEER (and the roles above it) may open the app, not the analysts.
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

# Lets the board start the run task by hand (EXECUTE TASK). One task only.
resource "snowflake_grant_privileges_to_account_role" "dbt_ops_run_task" {
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.streamlit_app.name
  privileges        = ["OPERATE"]

  on_schema_object {
    object_type = "TASK"
    object_name = "${snowflake_schema.this["PROD.OPS"].fully_qualified_name}.\"TASK_DBT_RUN\""
  }
}

# To show model source: a file format that returns a whole file as one value, and READ on the
# repository stage. Re-run the GRANT if the Git repository object is ever replaced.
resource "snowflake_file_format_csv" "dbt_ops_text" {
  provider = snowflake.fintech

  database = snowflake_schema.this["PROD.OPS"].database
  schema   = snowflake_schema.this["PROD.OPS"].name
  name     = "TEXT_FILE_FORMAT"

  field_delimiter  = "NONE"
  record_delimiter = "NONE"
  skip_header      = 0
  comment          = "Reads a whole text file as one value (model source in the dbt Ops board)."
}

resource "snowflake_grant_privileges_to_account_role" "dbt_ops_text_format" {
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.streamlit_app.name
  privileges        = ["USAGE"]

  on_schema_object {
    object_type = "FILE FORMAT"
    object_name = snowflake_file_format_csv.dbt_ops_text.fully_qualified_name
  }
}

resource "snowflake_execute" "dbt_ops_repo_read" {
  provider = snowflake.fintech

  execute = "GRANT READ ON GIT REPOSITORY FINTECH_PROD.OPS.FINTECH_REPO TO ROLE ${snowflake_account_role.streamlit_app.name}"
  revert  = "REVOKE READ ON GIT REPOSITORY FINTECH_PROD.OPS.FINTECH_REPO FROM ROLE ${snowflake_account_role.streamlit_app.name}"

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

# Engineers (and the roles above them) only: the board can start a dbt run.
resource "snowflake_grant_privileges_to_account_role" "dbt_ops_usage" {
  provider = snowflake.streamlit

  account_role_name = snowflake_account_role.data_engineer.name
  privileges        = ["USAGE"]

  on_schema_object {
    object_type = "STREAMLIT"
    object_name = snowflake_streamlit.dbt_ops.fully_qualified_name
  }
}
