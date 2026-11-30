# =====================================================================
# users.tf
# SVC_DBT_EXEC is a service user (TYPE = SERVICE): password login is not
# possible, so key-pair authentication is enforced.
#
# The bootstrap admin user (SVC_ADMIN, ACCOUNTADMIN) is created manually and
# deliberately NOT managed here: it is the identity Terraform itself runs as.
# =====================================================================

resource "snowflake_service_user" "svc_dbt_exec" {
  provider = snowflake.securityadmin

  name              = "SVC_DBT_EXEC"
  comment           = "Service account strictly for dbt execution. Key-pair auth only."
  default_role      = snowflake_account_role.data_engineer.name
  default_warehouse = snowflake_warehouse.this["WH_DBT_M"].name
  default_namespace = "${snowflake_database.this["DEV"].name}.${snowflake_schema.this["DEV.SILVER"].name}"
  rsa_public_key    = var.dbt_public_key
}

# ---------------------------------------------------------------------
# Role assignments
# ---------------------------------------------------------------------
resource "snowflake_grant_account_role" "svc_dbt_exec_engineer" {
  provider  = snowflake.securityadmin
  role_name = snowflake_account_role.data_engineer.name
  user_name = snowflake_service_user.svc_dbt_exec.name
}
