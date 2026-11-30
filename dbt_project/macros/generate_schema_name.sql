{#-
  Use the configured schema name exactly (SILVER, GOLD) instead of dbt's
  default "<target schema>_<custom schema>" concatenation, so models land in
  the medallion schemas that the Terraform foundation created and granted.
-#}
{% macro generate_schema_name(custom_schema_name, node) -%}
    {%- if custom_schema_name is none -%}
        {{ target.schema | trim }}
    {%- else -%}
        {{ custom_schema_name | trim }}
    {%- endif -%}
{%- endmacro %}
