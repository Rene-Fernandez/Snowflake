# =====================================================================
# variables.tf
# =====================================================================

variable "dbt_public_key" {
  description = "RSA public key for SVC_DBT_EXEC: base64 body on ONE line, without the BEGIN/END PUBLIC KEY lines."
  type        = string

  validation {
    condition     = !can(regex("-----", var.dbt_public_key)) && !can(regex("\\s", var.dbt_public_key))
    error_message = "Provide the key body only: no BEGIN/END lines, no spaces or line breaks."
  }
}

variable "prod_data_retention_days" {
  description = "Time Travel retention for FINTECH_PROD. Values above 1 require Enterprise edition or higher."
  type        = number
  default     = 7

  validation {
    condition     = var.prod_data_retention_days >= 0 && var.prod_data_retention_days <= 90
    error_message = "Retention must be between 0 and 90 days."
  }
}

variable "dev_data_retention_days" {
  description = "Time Travel retention for FINTECH_DEV."
  type        = number
  default     = 1

  validation {
    condition     = var.dev_data_retention_days >= 0 && var.dev_data_retention_days <= 90
    error_message = "Retention must be between 0 and 90 days."
  }
}

variable "warehouse_auto_suspend_seconds" {
  description = "Auto-suspend timeout applied to every warehouse."
  type        = number
  default     = 60
}

variable "analytics_min_clusters" {
  description = "Minimum clusters for WH_ANALYTICS_L (multi-cluster requires Enterprise edition or higher)."
  type        = number
  default     = 1
}

variable "analytics_max_clusters" {
  description = "Maximum clusters for WH_ANALYTICS_L."
  type        = number
  default     = 3
}

variable "git_allowed_prefix" {
  description = "HTTPS URL prefix Snowflake may clone from for native dbt execution (account or organization URL on GitHub)."
  type        = string
  default     = "https://github.com/Rene-Fernandez"
}

variable "finops_account_credit_quota" {
  description = "Monthly credit quota of the account-level resource monitor RM_ACCOUNT."
  type        = number
  default     = 40
}

variable "finops_notify_users" {
  description = "Users who receive resource monitor notifications (must have a verified email). Empty means account administrators only."
  type        = list(string)
  default     = []
}
