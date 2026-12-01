# =====================================================================
# governance.tf
# Data governance in FINTECH_PROD.GOV, owned by RL_GOVERNANCE_ADMIN:
#   * Tags: PII_TYPE (propagating) and SENSITIVITY
#   * Tag-based dynamic data masking (policies bound to the PII_TYPE tag)
#   * Row access policy driven by a role -> country mapping table (ABAC)
#
# Design notes
#   * Tags are set once, on the BRONZE columns. PII_TYPE propagates through
#     views and data movement (CTAS), so the SILVER views and GOLD tables that
#     dbt rebuilds stay masked without re-attaching anything.
#   * Clear text is visible to RL_DATA_ENGINEER (dbt needs it to build the
#     marts) and RL_GOVERNANCE_ADMIN. RL_DATA_ENGINEER inherits RL_DATA_ANALYST,
#     so every policy tests the engineer/governance roles explicitly first.
#   * Row access policies do not propagate; dbt re-attaches the policy to
#     fct_transactions with a post-hook after every rebuild.
# =====================================================================

locals {
  gov_db     = snowflake_database.this["PROD"].name
  gov_schema = snowflake_schema.this["PROD.GOV"].name
  gov_fqn    = "${local.gov_db}.${local.gov_schema}"

  # Roles that always see clear text and all rows.
  privileged_roles_sql = "IS_ROLE_IN_SESSION('RL_DATA_ENGINEER') OR IS_ROLE_IN_SESSION('RL_GOVERNANCE_ADMIN')"

  # Sensitive BRONZE columns: PII_TYPE value and SENSITIVITY level.
  sensitive_columns = {
    "CUSTOMERS_RAW.EMAIL"          = { pii = "EMAIL", sensitivity = "CONFIDENTIAL" }
    "CUSTOMERS_RAW.PHONE_NUMBER"   = { pii = "PHONE", sensitivity = "CONFIDENTIAL" }
    "CUSTOMERS_RAW.DATE_OF_BIRTH"  = { pii = "DOB", sensitivity = "CONFIDENTIAL" }
    "CUSTOMERS_RAW.NATIONAL_ID"    = { pii = "NATIONAL_ID", sensitivity = "RESTRICTED" }
    "TRANSACTIONS_RAW.CARD_NUMBER" = { pii = "CARD_NUMBER", sensitivity = "RESTRICTED" }
  }
}

# ---------------------------------------------------------------------
# Demo analyst roles for regional row access. Each inherits RL_DATA_ANALYST
# (same SELECT rights and masking) but is limited to one region by the row
# access policy.
# ---------------------------------------------------------------------
resource "snowflake_account_role" "analyst_na" {
  provider = snowflake.securityadmin
  name     = "RL_ANALYST_NA"
  comment  = "Analyst limited to North America rows (row access policy demo)."
}

resource "snowflake_account_role" "analyst_eu" {
  provider = snowflake.securityadmin
  name     = "RL_ANALYST_EU"
  comment  = "Analyst limited to Europe rows (row access policy demo)."
}

resource "snowflake_grant_account_role" "analyst_to_na" {
  provider         = snowflake.securityadmin
  role_name        = snowflake_account_role.data_analyst.name
  parent_role_name = snowflake_account_role.analyst_na.name
}

resource "snowflake_grant_account_role" "analyst_to_eu" {
  provider         = snowflake.securityadmin
  role_name        = snowflake_account_role.data_analyst.name
  parent_role_name = snowflake_account_role.analyst_eu.name
}

# Roles and demo roles are granted DIRECTLY to the bootstrap admin user.
# Inheritance through ACCOUNTADMIN does not make a role usable as a login role
# for this user, so Terraform (governance alias) and the governance demo
# need direct grants. SVC_ADMIN itself stays unmanaged by Terraform.
resource "snowflake_grant_account_role" "svc_admin_personas" {
  for_each = {
    GOVERNANCE = snowflake_account_role.governance_admin.name
    ANALYST    = snowflake_account_role.data_analyst.name
    ANALYST_NA = snowflake_account_role.analyst_na.name
    ANALYST_EU = snowflake_account_role.analyst_eu.name
  }
  provider = snowflake.securityadmin

  role_name = each.value
  user_name = "SVC_ADMIN"
}

# ---------------------------------------------------------------------
# Tags
# ---------------------------------------------------------------------
resource "snowflake_tag" "pii_type" {
  provider = snowflake.governance

  database  = local.gov_db
  schema    = local.gov_schema
  name      = "PII_TYPE"
  comment   = "Kind of personal data: EMAIL, PHONE, DOB, NATIONAL_ID or CARD_NUMBER. Propagates to dependent views and tables; drives the masking policies."
  propagate = "ON_DEPENDENCY_AND_DATA_MOVEMENT"

  # The masking policies are bound to this tag by snowflake_execute.pii_type_masking
  # below. They cannot be listed here: MASK_PII_STRING reads this tag in its body
  # (SYSTEM$GET_TAG_ON_CURRENT_COLUMN), so the tag must exist before the policy,
  # which would otherwise be a circular dependency.
  lifecycle {
    ignore_changes = [masking_policies]
  }
}

resource "snowflake_execute" "pii_type_masking" {
  for_each = {
    STRING = snowflake_masking_policy.pii_string.fully_qualified_name
    DATE   = snowflake_masking_policy.pii_date.fully_qualified_name
  }
  provider = snowflake.governance

  execute = "ALTER TAG ${snowflake_tag.pii_type.fully_qualified_name} SET MASKING POLICY ${each.value}"
  revert  = "ALTER TAG ${snowflake_tag.pii_type.fully_qualified_name} UNSET MASKING POLICY ${each.value}"
}

resource "snowflake_tag" "sensitivity" {
  provider = snowflake.governance

  database               = local.gov_db
  schema                 = local.gov_schema
  name                   = "SENSITIVITY"
  comment                = "Data classification level."
  ordered_allowed_values = ["INTERNAL", "CONFIDENTIAL", "RESTRICTED"]
}

# ---------------------------------------------------------------------
# Masking policies (bound to the PII_TYPE tag)
# ---------------------------------------------------------------------
resource "snowflake_masking_policy" "pii_string" {
  provider = snowflake.governance

  database         = local.gov_db
  schema           = local.gov_schema
  name             = "MASK_PII_STRING"
  return_data_type = "VARCHAR"
  comment          = "Masks string PII by the PII_TYPE tag value of the column."

  depends_on = [snowflake_tag.pii_type]

  argument {
    name = "val"
    type = "VARCHAR"
  }

  body = <<-EOT
    CASE
      WHEN ${local.privileged_roles_sql} THEN val
      WHEN val IS NULL THEN NULL
      ELSE CASE SYSTEM$GET_TAG_ON_CURRENT_COLUMN('${local.gov_fqn}.PII_TYPE')
        WHEN 'EMAIL'       THEN REGEXP_REPLACE(val, '^(.)[^@]*@', '\\1***@')
        WHEN 'PHONE'       THEN '***-***-' || RIGHT(REGEXP_REPLACE(val, '[^0-9]', ''), 4)
        WHEN 'NATIONAL_ID' THEN '***-**-' || RIGHT(REGEXP_REPLACE(val, '[^0-9]', ''), 4)
        WHEN 'CARD_NUMBER' THEN REPEAT('*', 12) || RIGHT(val, 4)
        ELSE '*****'
      END
    END
  EOT
}

resource "snowflake_masking_policy" "pii_date" {
  provider = snowflake.governance

  database         = local.gov_db
  schema           = local.gov_schema
  name             = "MASK_PII_DATE"
  return_data_type = "DATE"
  comment          = "Reduces a date of birth to its year."

  argument {
    name = "val"
    type = "DATE"
  }

  body = <<-EOT
    CASE
      WHEN ${local.privileged_roles_sql} THEN val
      WHEN val IS NULL THEN NULL
      ELSE DATE_FROM_PARTS(YEAR(val), 1, 1)
    END
  EOT
}

# ---------------------------------------------------------------------
# Tag associations on the sensitive BRONZE columns
# ---------------------------------------------------------------------
resource "snowflake_tag_association" "pii_type" {
  for_each = local.sensitive_columns
  provider = snowflake.governance

  tag_id             = snowflake_tag.pii_type.fully_qualified_name
  tag_value          = each.value.pii
  object_type        = "COLUMN"
  object_identifiers = ["${local.gov_db}.BRONZE.${each.key}"]
}

resource "snowflake_tag_association" "sensitivity" {
  for_each = local.sensitive_columns
  provider = snowflake.governance

  tag_id             = snowflake_tag.sensitivity.fully_qualified_name
  tag_value          = each.value.sensitivity
  object_type        = "COLUMN"
  object_identifiers = ["${local.gov_db}.BRONZE.${each.key}"]
}

# ---------------------------------------------------------------------
# Row access: role -> country mapping and the policy that reads it
# ---------------------------------------------------------------------
resource "snowflake_table" "region_access" {
  provider = snowflake.governance

  database = local.gov_db
  schema   = local.gov_schema
  name     = "REGION_ACCESS"
  comment  = "Maps a primary role to the countries it may see. COUNTRY = '*' means all."

  column {
    name = "ROLE_NAME"
    type = "VARCHAR"
  }

  column {
    name = "COUNTRY"
    type = "VARCHAR"
  }
}

# Seed rows, managed declaratively: the revert statement removes them again.
resource "snowflake_execute" "region_access_seed" {
  provider = snowflake.governance

  execute = <<-EOT
    INSERT INTO ${local.gov_fqn}.REGION_ACCESS (ROLE_NAME, COUNTRY)
    SELECT column1, column2 FROM VALUES
      ('RL_DATA_ANALYST', '*'),
      ('RL_ANALYST_NA', 'US'), ('RL_ANALYST_NA', 'CA'), ('RL_ANALYST_NA', 'MX'),
      ('RL_ANALYST_EU', 'DE'), ('RL_ANALYST_EU', 'ES'), ('RL_ANALYST_EU', 'FR'), ('RL_ANALYST_EU', 'GB')
  EOT
  revert  = "DELETE FROM ${local.gov_fqn}.REGION_ACCESS"

  depends_on = [snowflake_table.region_access]
}

resource "snowflake_row_access_policy" "transaction_region" {
  provider = snowflake.governance

  database = local.gov_db
  schema   = local.gov_schema
  name     = "RAP_TRANSACTION_REGION"
  comment  = "Regional analysts see only the countries mapped to their primary role."

  argument {
    name = "country"
    type = "VARCHAR"
  }

  # CURRENT_ROLE() (the primary role) is used on purpose: the regional roles
  # inherit RL_DATA_ANALYST, so IS_ROLE_IN_SESSION would let them see everything.
  body = <<-EOT
    ${local.privileged_roles_sql}
    OR EXISTS (
      SELECT 1
      FROM ${local.gov_fqn}.REGION_ACCESS m
      WHERE m.ROLE_NAME = CURRENT_ROLE()
        AND (m.COUNTRY = '*' OR m.COUNTRY = country)
    )
  EOT

  depends_on = [snowflake_execute.region_access_seed]
}

# dbt (RL_DATA_ENGINEER) attaches this policy to fct_transactions in a post-hook.
resource "snowflake_grant_privileges_to_account_role" "engineer_apply_rap" {
  provider = snowflake.governance

  account_role_name = snowflake_account_role.data_engineer.name
  privileges        = ["APPLY"]

  on_schema_object {
    object_type = "ROW ACCESS POLICY"
    object_name = snowflake_row_access_policy.transaction_region.fully_qualified_name
  }
}

# The post-hook needs to resolve the policy by name, which requires USAGE on
# the GOV schema (data schema grants deliberately exclude GOV).
resource "snowflake_grant_privileges_to_account_role" "engineer_gov_usage" {
  provider = snowflake.governance

  account_role_name = snowflake_account_role.data_engineer.name
  privileges        = ["USAGE"]

  on_schema {
    schema_name = snowflake_schema.this["PROD.GOV"].fully_qualified_name
  }
}
