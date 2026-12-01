-- Transaction fact joined to customer attributes needed for risk analytics.
-- Row access policies do not propagate, and dbt rebuilds this table with
-- CREATE OR REPLACE, so the policy is re-attached after every build.
{{
    config(
        post_hook=[
            "alter table {{ this }} add row access policy FINTECH_PROD.GOV.RAP_TRANSACTION_REGION on (transaction_country)"
        ]
    )
}}

select
    t.transaction_id,
    t.customer_id,
    t.card_number,
    t.merchant_name,
    t.merchant_category,
    t.amount,
    t.currency,
    t.transaction_ts,
    t.transaction_date,
    t.channel,
    t.status,
    t.country                as transaction_country,
    t.is_fraud,
    c.customer_segment,
    c.risk_rating,
    c.country                as customer_country,
    (t.country <> c.country) as is_cross_border
from {{ ref('stg_transactions') }} t
join {{ ref('stg_customers') }} c using (customer_id)
