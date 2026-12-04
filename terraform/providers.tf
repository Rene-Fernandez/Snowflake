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

# Owns the Streamlit app and its stage in FINTECH_PROD.GOLD. The app runs with
# its owner's rights, so the owner must be this masked-only role (see
# roles.tf and streamlit.tf). The connecting user must hold RL_STREAMLIT_APP
# directly (streamlit.tf, svc_admin_streamlit).
provider "snowflake" {
  alias     = "streamlit"
  role      = "RL_STREAMLIT_APP"
  warehouse = "WH_ANALYTICS_L"
}

# Owns the policies and tags in the GOV schema. The connecting user must hold
# RL_GOVERNANCE_ADMIN directly (see governance.tf, svc_admin_personas).
provider "snowflake" {
  alias     = "governance"
  role      = "RL_GOVERNANCE_ADMIN"
  warehouse = "WH_SECURITY_XS" # policy and tag operations run queries and need a warehouse

  # snowflake_table is still a preview resource in this provider version.
  preview_features_enabled = ["snowflake_table_resource"]
}
