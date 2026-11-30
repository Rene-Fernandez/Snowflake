# =====================================================================
# providers.tf
#
# Authentication comes ONLY from environment variables (see ../.env.example):
#   SNOWFLAKE_ORGANIZATION_NAME, SNOWFLAKE_ACCOUNT_NAME, SNOWFLAKE_USER,
#   SNOWFLAKE_AUTHENTICATOR=SNOWFLAKE_JWT, SNOWFLAKE_PRIVATE_KEY
# No credentials are hardcoded and none appear in Terraform state.
#
# Three provider aliases mirror Snowflake's separation of duties, so each
# object is owned by the role that should own it:
#   securityadmin : custom roles, role grants, users
#   admin         : account-level privileges and system-role grants
#   fintech       : databases, schemas, warehouses (owned by RL_SYSADMIN_FINTECH)
# =====================================================================

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    snowflake = {
      # The provider moved from the Snowflake-Labs to the snowflakedb namespace.
      source  = "snowflakedb/snowflake"
      version = "~> 2.20"
    }
  }
}

provider "snowflake" {
  alias = "securityadmin"
  role  = "SECURITYADMIN"
}

provider "snowflake" {
  alias = "admin"
  role  = "ACCOUNTADMIN"
}

# Uses a role that this configuration creates. On the very first apply see
# the bootstrap note in ../README.md.
provider "snowflake" {
  alias = "fintech"
  role  = "RL_SYSADMIN_FINTECH"
}
