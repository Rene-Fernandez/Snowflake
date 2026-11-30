# =====================================================================
# ops.tf
# Prerequisites for running dbt natively in Snowflake (dbt Projects on
# Snowflake, scheduled with Snowflake Tasks).
#
#   * API integration so Snowflake can clone the (public) GitHub repository
#   * Privileges for RL_DATA_ENGINEER to create the Git repository and the
#     dbt project object in the OPS schemas
#
# The Git repository, dbt project object and tasks themselves are deployed
# by scripts/02_dbt_native_setup.sql.
# =====================================================================

# API_PROVIDER = git_https_api. No authentication secret is attached because
# the repository is public; a private repository would add
# allowed_authentication_secrets here (and GIT_CREDENTIALS on the repository).
resource "snowflake_api_integration_git_repository_token" "github" {
  provider = snowflake.admin

  name                 = "GITHUB_API_INTEGRATION"
  api_allowed_prefixes = [var.git_allowed_prefix]
  enabled              = true
  comment              = "Lets Snowflake clone the Fintech demo repository for native dbt execution."
}

resource "snowflake_grant_privileges_to_account_role" "engineer_git_integration" {
  provider = snowflake.admin

  account_role_name = snowflake_account_role.data_engineer.name
  privileges        = ["USAGE"]

  on_account_object {
    object_type = "INTEGRATION"
    object_name = snowflake_api_integration_git_repository_token.github.name
  }
}

locals {
  ops_schema_keys = [for k, v in local.schemas : k if v.name == "OPS"]
}

resource "snowflake_grant_privileges_to_account_role" "engineer_ops" {
  for_each = toset(local.ops_schema_keys)
  provider = snowflake.fintech

  account_role_name = snowflake_account_role.data_engineer.name
  privileges        = ["CREATE GIT REPOSITORY", "CREATE DBT PROJECT"]

  on_schema {
    schema_name = snowflake_schema.this[each.key].fully_qualified_name
  }
}
