# =====================================================================
# users.tf
# Both users are service users (TYPE = SERVICE): password login is not
# possible, so key-pair authentication is enforced.
# =====================================================================

resource "snowflake_service_user" "rene_admin" {
  provider = snowflake.securityadmin

  name              = "RENE_ADMIN"
  comment           = "Master architect service account. Key-pair auth only."
  default_role      = snowflake_account_role.sysadmin_fintech.name
  default_warehouse = snowflake_warehouse.this["WH_SECURITY_XS"].name
  rsa_public_key    = var.admin_public_key
}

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
resource "snowflake_grant_account_role" "rene_admin_fintech" {
  provider  = snowflake.securityadmin
  role_name = snowflake_account_role.sysadmin_fintech.name
  user_name = snowflake_service_user.rene_admin.name
}

# Only ACCOUNTADMIN can grant the system roles ACCOUNTADMIN / SECURITYADMIN.
resource "snowflake_grant_account_role" "rene_admin_accountadmin" {
  provider  = snowflake.admin
  role_name = "ACCOUNTADMIN"
  user_name = snowflake_service_user.rene_admin.name
}

resource "snowflake_grant_account_role" "rene_admin_securityadmin" {
  provider  = snowflake.admin
  role_name = "SECURITYADMIN"
  user_name = snowflake_service_user.rene_admin.name
}

resource "snowflake_grant_account_role" "svc_dbt_exec_engineer" {
  provider  = snowflake.securityadmin
  role_name = snowflake_account_role.data_engineer.name
  user_name = snowflake_service_user.svc_dbt_exec.name
}
