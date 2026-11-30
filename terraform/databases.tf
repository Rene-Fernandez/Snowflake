# =====================================================================
# databases.tf
# Databases and medallion schemas, created and owned by RL_SYSADMIN_FINTECH.
# =====================================================================

locals {
  databases = {
    PROD = {
      name      = "FINTECH_PROD"
      retention = var.prod_data_retention_days
      comment   = "Production Fintech data (medallion architecture)."
    }
    DEV = {
      name      = "FINTECH_DEV"
      retention = var.dev_data_retention_days
      comment   = "Development environment. Intended zero-copy clone target of FINTECH_PROD."
    }
  }

  schema_comments = {
    BRONZE = "Raw ingestion layer."
    SILVER = "Cleansed and joined layer."
    GOLD   = "Business-level aggregations."
    GOV    = "Row access policies, masking policies and tags."
    OPS    = "Operational objects: Git repository, dbt project object and scheduling tasks."
  }

  # Flattened map keyed "PROD.BRONZE", "DEV.GOV", ...
  schemas = {
    for pair in setproduct(keys(local.databases), keys(local.schema_comments)) :
    "${pair[0]}.${pair[1]}" => {
      db   = pair[0]
      name = pair[1]
    }
  }
}

resource "snowflake_database" "this" {
  for_each = local.databases
  provider = snowflake.fintech

  name                        = each.value.name
  comment                     = each.value.comment
  data_retention_time_in_days = each.value.retention

  depends_on = [
    snowflake_grant_account_role.fintech_to_sysadmin,
    snowflake_grant_privileges_to_account_role.fintech_account,
  ]
}

# Managed access: only the schema owner (or MANAGE GRANTS) can grant
# privileges on objects inside, which keeps grants centrally controlled.
resource "snowflake_schema" "this" {
  for_each = local.schemas
  provider = snowflake.fintech

  database            = snowflake_database.this[each.value.db].name
  name                = each.value.name
  with_managed_access = "true"
  comment             = local.schema_comments[each.value.name]
}
