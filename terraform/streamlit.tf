# =====================================================================
# streamlit.tf
# Streamlit in Snowflake app "Fraud Detection & Risk Investigation" in
# FINTECH_PROD.GOLD, on WH_ANALYTICS_L (warehouse runtime), plus the grants
# for the Cortex semantic view script (scripts/07_cortex_semantic_setup.sql).
#
# Access model, read this first
#   A warehouse-runtime Streamlit app runs with its OWNER's rights. CURRENT_ROLE()
#   inside the app is the owner, never the viewer, so masking and row access
#   policies are evaluated for the owner for every viewer. Therefore:
#     * The owner is RL_STREAMLIT_APP, a masked-only role (roles.tf). It owns
#       the stage and the app, and nothing else. No clear-text PII is reachable
#       through the app, whoever opens it.
#     * RL_STREAMLIT_APP is mapped to all countries ('*') in GOV.REGION_ACCESS,
#       so the app shows every region, masked.
#     * USAGE on the app goes to RL_DATA_ANALYST. Roles that inherit it
#       (RL_ANALYST_NA, RL_ANALYST_EU, RL_DATA_ENGINEER) can open the app too, so a
#       regional analyst sees ALL regions inside the app, masked. This is the
#       trade-off of owner's rights. Per-persona row access is shown in
#       scripts/03_governance_demo.sql. True per-viewer enforcement needs
#       restricted caller's rights (container runtime), which this provider
#       version's snowflake_streamlit resource cannot create.
#
# Deploy order
#   1. terraform apply (creates the role, stage and app object)
#   2. make streamlit-deploy   (uploads the app files to the stage)
# =====================================================================

# The connecting admin user needs the owner role directly (same reason as
# governance.tf, svc_admin_personas): inheritance does not make it a login role.
resource "snowflake_grant_account_role" "svc_admin_streamlit" {
  provider  = snowflake.securityadmin
  role_name = snowflake_account_role.streamlit_app.name
  user_name = "SVC_ADMIN"
}

# ---------------------------------------------------------------------
# Privileges on the GOLD schema (granted by its owner, RL_SYSADMIN_FINTECH)
# ---------------------------------------------------------------------
resource "snowflake_grant_privileges_to_account_role" "streamlit_app_gold" {
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.streamlit_app.name
  privileges        = ["CREATE STAGE", "CREATE STREAMLIT"]

  on_schema {
    schema_name = snowflake_schema.this["PROD.GOLD"].fully_qualified_name
  }
}

# The semantic view in GOLD is created by the engineer (script 07).
resource "snowflake_grant_privileges_to_account_role" "engineer_semantic_view" {
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.data_engineer.name
  privileges        = ["CREATE SEMANTIC VIEW"]

  on_schema {
    schema_name = snowflake_schema.this["PROD.GOLD"].fully_qualified_name
  }
}

# ---------------------------------------------------------------------
# RAG over the fraud policy PDF (scripts/08_rag_cortex_search_setup.sql)
# ---------------------------------------------------------------------
# The engineer creates the Cortex Search service in GOLD.
resource "snowflake_grant_privileges_to_account_role" "engineer_cortex_search" {
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.data_engineer.name
  privileges        = ["CREATE CORTEX SEARCH SERVICE"]

  on_schema {
    schema_name = snowflake_schema.this["PROD.GOLD"].fully_qualified_name
  }
}

# GOLD is a managed access schema: only the schema owner (granted through the
# fintech provider here) can grant on objects in it, so the engineer cannot grant
# USAGE on the service they create. A FUTURE grant covers the service the script
# creates; an ALL grant covers one that already exists. RL_STREAMLIT_APP inherits
# RL_DATA_ANALYST, and is granted explicitly as well so the intent is visible:
# the Streamlit app queries the service as its owner role.
locals {
  search_usage_roles = {
    data_analyst  = snowflake_account_role.data_analyst.name
    streamlit_app = snowflake_account_role.streamlit_app.name
  }
}

resource "snowflake_grant_privileges_to_account_role" "search_service_usage_all" {
  for_each = local.search_usage_roles
  provider = snowflake.fintech

  account_role_name = each.value
  privileges        = ["USAGE"]

  on_schema_object {
    all {
      object_type_plural = "CORTEX SEARCH SERVICES"
      in_schema          = snowflake_schema.this["PROD.GOLD"].fully_qualified_name
    }
  }
}

resource "snowflake_grant_privileges_to_account_role" "search_service_usage_future" {
  for_each = local.search_usage_roles
  provider = snowflake.fintech

  account_role_name = each.value
  privileges        = ["USAGE"]

  on_schema_object {
    future {
      object_type_plural = "CORTEX SEARCH SERVICES"
      in_schema          = snowflake_schema.this["PROD.GOLD"].fully_qualified_name
    }
  }
}

# ---------------------------------------------------------------------
# The app owner sees all countries (masked), like the global analyst
# ---------------------------------------------------------------------
resource "snowflake_execute" "region_access_streamlit" {
  provider = snowflake.governance

  execute = <<-EOT
    INSERT INTO ${local.gov_fqn}.REGION_ACCESS (ROLE_NAME, COUNTRY)
    SELECT 'RL_STREAMLIT_APP', '*'
  EOT
  revert  = "DELETE FROM ${local.gov_fqn}.REGION_ACCESS WHERE ROLE_NAME = 'RL_STREAMLIT_APP'"

  depends_on = [snowflake_execute.region_access_seed]
}

# ---------------------------------------------------------------------
# Stage and app, owned by RL_STREAMLIT_APP
# ---------------------------------------------------------------------
resource "snowflake_stage_internal" "streamlit" {
  provider = snowflake.streamlit

  database = local.gov_db
  schema   = snowflake_schema.this["PROD.GOLD"].name
  name     = "STREAMLIT_STAGE"
  comment  = "Source files of the Fraud Detection Streamlit app (uploaded by make streamlit-deploy)."

  # Streamlit stages must use server-side encryption.
  encryption {
    snowflake_sse {}
  }

  # The provider connects as RL_STREAMLIT_APP on WH_ANALYTICS_L: it needs the
  # role grant, the analyst inheritance (warehouse usage) and the schema privileges first.
  depends_on = [
    snowflake_grant_privileges_to_account_role.streamlit_app_gold,
    snowflake_grant_account_role.svc_admin_streamlit,
    snowflake_grant_account_role.analyst_to_streamlit,
    snowflake_grant_privileges_to_account_role.warehouse,
  ]
}

resource "snowflake_streamlit" "fraud_detection" {
  provider = snowflake.streamlit

  database        = local.gov_db
  schema          = snowflake_schema.this["PROD.GOLD"].name
  name            = "FRAUD_DETECTION_APP"
  title           = "Fraud Detection & Risk Investigation"
  stage           = snowflake_stage_internal.streamlit.fully_qualified_name
  main_file       = "fraud_detection_app.py"
  query_warehouse = "WH_ANALYTICS_L"
  comment         = "Interactive fraud and risk investigation with AI explanations. Runs with owner's rights as RL_STREAMLIT_APP (masked-only)."
}

# Analysts (and the roles that inherit RL_DATA_ANALYST) may open the app.
resource "snowflake_grant_privileges_to_account_role" "analyst_streamlit_usage" {
  provider = snowflake.streamlit

  account_role_name = snowflake_account_role.data_analyst.name
  privileges        = ["USAGE"]

  on_schema_object {
    object_type = "STREAMLIT"
    object_name = snowflake_streamlit.fraud_detection.fully_qualified_name
  }
}
