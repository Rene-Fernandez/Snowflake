# =====================================================================
# warehouses.tf
# Warehouses are created and owned by RL_SYSADMIN_FINTECH.
# =====================================================================

locals {
  warehouses = {
    WH_INGESTION_XS = {
      size         = "XSMALL"
      min_clusters = 1
      max_clusters = 1
      comment      = "Loading raw files into BRONZE."
    }
    WH_DBT_M = {
      size         = "MEDIUM"
      min_clusters = 1
      max_clusters = 1
      comment      = "Heavy transformation workloads (dbt)."
    }
    WH_ANALYTICS_L = {
      size         = "LARGE"
      min_clusters = var.analytics_min_clusters
      max_clusters = var.analytics_max_clusters
      comment      = "BI consumption. Multi-cluster auto-scaling for concurrency."
    }
    WH_SECURITY_XS = {
      size         = "XSMALL"
      min_clusters = 1
      max_clusters = 1
      comment      = "Admin and governance tasks."
    }
  }
}

resource "snowflake_warehouse" "this" {
  for_each = local.warehouses
  provider = snowflake.fintech

  name                = each.key
  warehouse_size      = each.value.size
  auto_suspend        = var.warehouse_auto_suspend_seconds
  initially_suspended = true
  min_cluster_count   = each.value.min_clusters
  max_cluster_count   = each.value.max_clusters
  scaling_policy      = each.value.max_clusters > 1 ? "STANDARD" : null
  comment             = each.value.comment
  resource_monitor    = snowflake_resource_monitor.warehouse[each.key].name

  depends_on = [
    snowflake_grant_account_role.fintech_to_sysadmin,
    snowflake_grant_privileges_to_account_role.fintech_account,
  ]
}
