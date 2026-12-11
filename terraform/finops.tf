# =====================================================================
# finops.tf
# Cost control with resource monitors, plus cost-visibility views in GOV.
#
#   * One monitor per warehouse and one for the whole account (so the
#     unmanaged default warehouse COMPUTE_WH is covered too)
#   * Triggers: notify at 50/75/90%, suspend at 100% (running queries finish),
#     suspend immediately at 110%
#   * Quotas reset monthly. Credits are counted from monitor creation.
#
# Resource monitors can only be created by ACCOUNTADMIN, hence the admin alias.
# =====================================================================

locals {
  account_credit_quota = var.finops_account_credit_quota

  # Monthly credit quota per warehouse. WH_ANALYTICS_L is 20, not 8: the multicluster
  # demo (scripts/04) and the RAG index build both run there. 8 was used up on
  # 2026-12-04 and 12 by 2026-12-10, each time suspending the warehouse.
  warehouse_credit_quotas = {
    WH_DBT_M        = 8
    WH_ANALYTICS_L  = 20
    WH_INGESTION_XS = 2
    WH_SECURITY_XS  = 2
  }

  monitor_notify_triggers           = [50, 75, 90]
  monitor_suspend_trigger           = 100
  monitor_suspend_immediate_trigger = 110
}

resource "snowflake_resource_monitor" "account" {
  provider = snowflake.admin

  name            = "RM_ACCOUNT"
  credit_quota    = local.account_credit_quota
  frequency       = "MONTHLY"
  start_timestamp = "IMMEDIATELY"
  notify_users    = var.finops_notify_users

  notify_triggers           = local.monitor_notify_triggers
  suspend_trigger           = local.monitor_suspend_trigger
  suspend_immediate_trigger = local.monitor_suspend_immediate_trigger
}

resource "snowflake_resource_monitor" "warehouse" {
  for_each = local.warehouse_credit_quotas
  provider = snowflake.admin

  name            = "RM_${each.key}"
  credit_quota    = each.value
  frequency       = "MONTHLY"
  start_timestamp = "IMMEDIATELY"
  notify_users    = var.finops_notify_users

  notify_triggers           = local.monitor_notify_triggers
  suspend_trigger           = local.monitor_suspend_trigger
  suspend_immediate_trigger = local.monitor_suspend_immediate_trigger
}

# Account-level assignment. No dedicated resource exists for it, so it is a
# declaratively managed statement: the revert removes the assignment.
resource "snowflake_execute" "account_resource_monitor" {
  provider = snowflake.admin

  execute = "ALTER ACCOUNT SET RESOURCE_MONITOR = ${snowflake_resource_monitor.account.name}"
  revert  = "ALTER ACCOUNT UNSET RESOURCE_MONITOR"
}

# ---------------------------------------------------------------------
# Cost visibility (owned by RL_GOVERNANCE_ADMIN, which already holds
# IMPORTED PRIVILEGES on the SNOWFLAKE database). ACCOUNT_USAGE views lag by
# up to a few hours.
# ---------------------------------------------------------------------
resource "snowflake_view" "credits_daily" {
  provider = snowflake.governance

  database = local.gov_db
  schema   = local.gov_schema
  name     = "V_CREDITS_DAILY"
  comment  = "Credits used per warehouse per day."

  statement = <<-EOT
    SELECT
      DATE_TRUNC('day', START_TIME)::DATE AS USAGE_DATE,
      WAREHOUSE_NAME,
      ROUND(SUM(CREDITS_USED_COMPUTE), 4) AS COMPUTE_CREDITS,
      ROUND(SUM(CREDITS_USED_CLOUD_SERVICES), 4) AS CLOUD_SERVICES_CREDITS,
      ROUND(SUM(CREDITS_USED), 4) AS TOTAL_CREDITS
    FROM SNOWFLAKE.ACCOUNT_USAGE.WAREHOUSE_METERING_HISTORY
    GROUP BY 1, 2
  EOT
}

resource "snowflake_view" "credits_month_to_date" {
  provider = snowflake.governance

  database = local.gov_db
  schema   = local.gov_schema
  name     = "V_CREDITS_MONTH_TO_DATE"
  comment  = "Month-to-date credits per warehouse and their share of the account total."

  statement = <<-EOT
    WITH mtd AS (
      SELECT WAREHOUSE_NAME, SUM(CREDITS_USED) AS CREDITS
      FROM SNOWFLAKE.ACCOUNT_USAGE.WAREHOUSE_METERING_HISTORY
      WHERE START_TIME >= DATE_TRUNC('month', CURRENT_DATE())
      GROUP BY 1
    )
    SELECT
      WAREHOUSE_NAME,
      ROUND(CREDITS, 4) AS CREDITS_MTD,
      ROUND(100 * CREDITS / NULLIF(SUM(CREDITS) OVER (), 0), 1) AS PCT_OF_TOTAL,
      ROUND(100 * SUM(CREDITS) OVER () / ${local.account_credit_quota}, 1) AS PCT_OF_ACCOUNT_QUOTA
    FROM mtd
  EOT
}

resource "snowflake_view" "query_cost_by_tag" {
  provider = snowflake.governance

  database = local.gov_db
  schema   = local.gov_schema
  name     = "V_QUERY_COST_BY_TAG"
  comment  = "Compute credits attributed to queries, grouped by query tag, user and role."

  statement = <<-EOT
    SELECT
      COALESCE(NULLIF(q.QUERY_TAG, ''), '(untagged)') AS QUERY_TAG,
      q.USER_NAME,
      q.ROLE_NAME,
      q.WAREHOUSE_NAME,
      COUNT(*) AS QUERIES,
      ROUND(SUM(a.CREDITS_ATTRIBUTED_COMPUTE), 6) AS ATTRIBUTED_COMPUTE_CREDITS
    FROM SNOWFLAKE.ACCOUNT_USAGE.QUERY_ATTRIBUTION_HISTORY a
    JOIN SNOWFLAKE.ACCOUNT_USAGE.QUERY_HISTORY q USING (QUERY_ID)
    GROUP BY 1, 2, 3, 4
  EOT
}
