# =====================================================================
# roles.tf
# Custom roles, role hierarchy and all privileges.
#
# Hierarchy (child -> parent):
#   RL_DATA_ANALYST -> RL_DATA_ENGINEER -> RL_SYSADMIN_FINTECH -> SYSADMIN
#   RL_GOVERNANCE_ADMIN                 -> RL_SYSADMIN_FINTECH
#
# NOTE: RL_DATA_ENGINEER inherits RL_DATA_ANALYST, so masking and row access
# policies written against the analyst role also apply to engineers unless a
# policy explicitly exempts them.
# =====================================================================

# ---------------------------------------------------------------------
# Roles (owned by SECURITYADMIN)
# ---------------------------------------------------------------------
resource "snowflake_account_role" "sysadmin_fintech" {
  provider = snowflake.securityadmin
  name     = "RL_SYSADMIN_FINTECH"
  comment  = "Owns Fintech databases and warehouses. Child of SYSADMIN."
}

resource "snowflake_account_role" "data_engineer" {
  provider = snowflake.securityadmin
  name     = "RL_DATA_ENGINEER"
  comment  = "Read/write on BRONZE, SILVER and GOLD. Executes dbt."
}

resource "snowflake_account_role" "data_analyst" {
  provider = snowflake.securityadmin
  name     = "RL_DATA_ANALYST"
  comment  = "Read-only on SILVER and GOLD. Subject to masking and row access policies."
}

resource "snowflake_account_role" "governance_admin" {
  provider = snowflake.securityadmin
  name     = "RL_GOVERNANCE_ADMIN"
  comment  = "Owns the GOV schema: masking policies, row access policies and tags."
}

# ---------------------------------------------------------------------
# Role hierarchy
# ---------------------------------------------------------------------
resource "snowflake_grant_account_role" "analyst_to_engineer" {
  provider         = snowflake.securityadmin
  role_name        = snowflake_account_role.data_analyst.name
  parent_role_name = snowflake_account_role.data_engineer.name
}

resource "snowflake_grant_account_role" "engineer_to_fintech" {
  provider         = snowflake.securityadmin
  role_name        = snowflake_account_role.data_engineer.name
  parent_role_name = snowflake_account_role.sysadmin_fintech.name
}

resource "snowflake_grant_account_role" "governance_to_fintech" {
  provider         = snowflake.securityadmin
  role_name        = snowflake_account_role.governance_admin.name
  parent_role_name = snowflake_account_role.sysadmin_fintech.name
}

resource "snowflake_grant_account_role" "fintech_to_sysadmin" {
  provider         = snowflake.securityadmin
  role_name        = snowflake_account_role.sysadmin_fintech.name
  parent_role_name = "SYSADMIN"
}

# Owner of the Streamlit app. Streamlit in Snowflake (warehouse runtime) runs
# an app with its OWNER's rights, so this role decides what every viewer of the
# app can see. It inherits RL_DATA_ANALYST and is deliberately NOT exempt from
# the masking or row access policies (those exempt only RL_DATA_ENGINEER and
# RL_GOVERNANCE_ADMIN): the app can never show clear-text PII, whoever opens it.
resource "snowflake_account_role" "streamlit_app" {
  provider = snowflake.securityadmin
  name     = "RL_STREAMLIT_APP"
  comment  = "Owns the Fraud Detection Streamlit app. Masked-only: inherits RL_DATA_ANALYST, no policy exemption."
}

resource "snowflake_grant_account_role" "analyst_to_streamlit" {
  provider         = snowflake.securityadmin
  role_name        = snowflake_account_role.data_analyst.name
  parent_role_name = snowflake_account_role.streamlit_app.name
}

resource "snowflake_grant_account_role" "streamlit_to_fintech" {
  provider         = snowflake.securityadmin
  role_name        = snowflake_account_role.streamlit_app.name
  parent_role_name = snowflake_account_role.sysadmin_fintech.name
}

# ---------------------------------------------------------------------
# Account-level privileges (ACCOUNTADMIN)
# ---------------------------------------------------------------------
resource "snowflake_grant_privileges_to_account_role" "fintech_account" {
  provider          = snowflake.admin
  account_role_name = snowflake_account_role.sysadmin_fintech.name
  privileges        = ["CREATE DATABASE", "CREATE WAREHOUSE"]
  on_account        = true
}

resource "snowflake_grant_privileges_to_account_role" "governance_account" {
  provider          = snowflake.admin
  account_role_name = snowflake_account_role.governance_admin.name
  privileges        = ["APPLY MASKING POLICY", "APPLY ROW ACCESS POLICY", "APPLY TAG"]
  on_account        = true
}

# Audit policy and tag coverage through SNOWFLAKE.ACCOUNT_USAGE
resource "snowflake_grant_privileges_to_account_role" "governance_snowflake_db" {
  provider          = snowflake.admin
  account_role_name = snowflake_account_role.governance_admin.name
  privileges        = ["IMPORTED PRIVILEGES"]

  on_account_object {
    object_type = "DATABASE"
    object_name = "SNOWFLAKE"
  }
}

# Cortex AI. SNOWFLAKE.CORTEX_USER is the database role behind the AI functions
# (AI_COMPLETE) and Cortex Analyst. Snowflake grants it to PUBLIC by default;
# the explicit grant keeps access in code if PUBLIC is later revoked. Analysts'
# child roles (regional analysts, engineers, the Streamlit owner) inherit it.
# AI functions can still be restricted on trial accounts regardless of this grant.
resource "snowflake_grant_database_role" "analyst_cortex_user" {
  provider           = snowflake.admin
  database_role_name = "\"SNOWFLAKE\".\"CORTEX_USER\""
  parent_role_name   = snowflake_account_role.data_analyst.name
}

# Streamlit apps that read context (CURRENT_ROLE in the app header and in the
# row access policy) need READ SESSION on the owner role.
resource "snowflake_grant_privileges_to_account_role" "streamlit_read_session" {
  provider          = snowflake.admin
  account_role_name = snowflake_account_role.streamlit_app.name
  privileges        = ["READ SESSION"]
  on_account        = true
}

# Run tasks (used later to schedule dbt)
resource "snowflake_grant_privileges_to_account_role" "engineer_account" {
  provider          = snowflake.admin
  account_role_name = snowflake_account_role.data_engineer.name
  privileges        = ["EXECUTE TASK"]
  on_account        = true
}

# ---------------------------------------------------------------------
# Warehouse privileges (granted by the owner, RL_SYSADMIN_FINTECH)
# ---------------------------------------------------------------------
locals {
  warehouse_grants = {
    "ENGINEER.WH_INGESTION_XS" = {
      role       = snowflake_account_role.data_engineer.name
      warehouse  = "WH_INGESTION_XS"
      privileges = ["USAGE", "OPERATE"]
    }
    "ENGINEER.WH_DBT_M" = {
      role       = snowflake_account_role.data_engineer.name
      warehouse  = "WH_DBT_M"
      privileges = ["USAGE", "OPERATE"]
    }
    "ANALYST.WH_ANALYTICS_L" = {
      role       = snowflake_account_role.data_analyst.name
      warehouse  = "WH_ANALYTICS_L"
      privileges = ["USAGE"]
    }
    "GOVERNANCE.WH_SECURITY_XS" = {
      role       = snowflake_account_role.governance_admin.name
      warehouse  = "WH_SECURITY_XS"
      privileges = ["USAGE", "OPERATE"]
    }
  }
}

resource "snowflake_grant_privileges_to_account_role" "warehouse" {
  for_each = local.warehouse_grants
  provider = snowflake.fintech

  account_role_name = each.value.role
  privileges        = each.value.privileges

  on_account_object {
    object_type = "WAREHOUSE"
    object_name = snowflake_warehouse.this[each.value.warehouse].name
  }
}

# ---------------------------------------------------------------------
# Database usage (PROD and DEV)
# ---------------------------------------------------------------------
locals {
  database_usage_roles = {
    ENGINEER   = snowflake_account_role.data_engineer.name
    ANALYST    = snowflake_account_role.data_analyst.name
    GOVERNANCE = snowflake_account_role.governance_admin.name
  }

  database_usage = {
    for pair in setproduct(keys(local.database_usage_roles), keys(local.databases)) :
    "${pair[0]}.${pair[1]}" => {
      role = local.database_usage_roles[pair[0]]
      db   = pair[1]
    }
  }
}

resource "snowflake_grant_privileges_to_account_role" "database_usage" {
  for_each = local.database_usage
  provider = snowflake.fintech

  account_role_name = each.value.role
  privileges        = ["USAGE"]

  on_account_object {
    object_type = "DATABASE"
    object_name = snowflake_database.this[each.value.db].name
  }
}

# ---------------------------------------------------------------------
# Schema privileges
#   RL_DATA_ENGINEER    : usage + create objects in BRONZE/SILVER/GOLD
#                         (GOLD included because dbt builds the GOLD layer)
#   RL_DATA_ANALYST     : usage + SELECT on SILVER/GOLD only (no BRONZE)
#   RL_GOVERNANCE_ADMIN : usage on data schemas (to apply policies/tags)
#                         and ownership of the GOV schema
# ---------------------------------------------------------------------
locals {
  data_schema_keys = [for k, v in local.schemas : k if v.name != "GOV"]
  read_schema_keys = [for k, v in local.schemas : k if contains(["SILVER", "GOLD"], v.name)]

  # SEMANTIC VIEWS: the schemas are managed access, so only the schema owner can
  # grant on objects in them. The semantic view in GOLD (scripts/07) is therefore
  # granted here, never with a GRANT statement in the script.
  analyst_object_types = ["TABLES", "VIEWS", "DYNAMIC TABLES", "SEMANTIC VIEWS"]

  analyst_object_grants = {
    for pair in setproduct(local.read_schema_keys, local.analyst_object_types) :
    "${pair[0]}.${replace(pair[1], " ", "_")}" => {
      schema_key  = pair[0]
      object_type = pair[1]
    }
  }
}

# --- Engineer ---------------------------------------------------------
resource "snowflake_grant_privileges_to_account_role" "engineer_schema" {
  for_each = toset(local.data_schema_keys)
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.data_engineer.name
  privileges = [
    "USAGE", "CREATE TABLE", "CREATE VIEW", "CREATE DYNAMIC TABLE", "CREATE STAGE",
    "CREATE FILE FORMAT", "CREATE STREAM", "CREATE TASK", "CREATE SEQUENCE",
    "CREATE FUNCTION", "CREATE PROCEDURE",
  ]

  on_schema {
    schema_name = snowflake_schema.this[each.key].fully_qualified_name
  }
}

# Covers tables created by roles other than the engineer
resource "snowflake_grant_privileges_to_account_role" "engineer_tables_all" {
  for_each = toset(local.data_schema_keys)
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.data_engineer.name
  privileges        = ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE"]

  on_schema_object {
    all {
      object_type_plural = "TABLES"
      in_schema          = snowflake_schema.this[each.key].fully_qualified_name
    }
  }
}

resource "snowflake_grant_privileges_to_account_role" "engineer_tables_future" {
  for_each = toset(local.data_schema_keys)
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.data_engineer.name
  privileges        = ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE"]

  on_schema_object {
    future {
      object_type_plural = "TABLES"
      in_schema          = snowflake_schema.this[each.key].fully_qualified_name
    }
  }
}

# --- Analyst ----------------------------------------------------------
resource "snowflake_grant_privileges_to_account_role" "analyst_schema" {
  for_each = toset(local.read_schema_keys)
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.data_analyst.name
  privileges        = ["USAGE"]

  on_schema {
    schema_name = snowflake_schema.this[each.key].fully_qualified_name
  }
}

resource "snowflake_grant_privileges_to_account_role" "analyst_objects_all" {
  for_each = local.analyst_object_grants
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.data_analyst.name
  privileges        = ["SELECT"]

  on_schema_object {
    all {
      object_type_plural = each.value.object_type
      in_schema          = snowflake_schema.this[each.value.schema_key].fully_qualified_name
    }
  }
}

resource "snowflake_grant_privileges_to_account_role" "analyst_objects_future" {
  for_each = local.analyst_object_grants
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.data_analyst.name
  privileges        = ["SELECT"]

  on_schema_object {
    future {
      object_type_plural = each.value.object_type
      in_schema          = snowflake_schema.this[each.value.schema_key].fully_qualified_name
    }
  }
}

# --- Governance -------------------------------------------------------
resource "snowflake_grant_privileges_to_account_role" "governance_schema_usage" {
  for_each = toset(local.data_schema_keys)
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.governance_admin.name
  privileges        = ["USAGE"]

  on_schema {
    schema_name = snowflake_schema.this[each.key].fully_qualified_name
  }
}

# The GOV schema belongs to the governance role (PROD and DEV).
resource "snowflake_grant_ownership" "gov_schema" {
  for_each = { for k, v in local.schemas : k => v if v.name == "GOV" }
  provider = snowflake.fintech

  account_role_name   = snowflake_account_role.governance_admin.name
  outbound_privileges = "COPY"

  on {
    object_type = "SCHEMA"
    object_name = snowflake_schema.this[each.key].fully_qualified_name
  }
}
