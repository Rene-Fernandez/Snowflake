-- Transaction fact joined to customer attributes needed for risk analytics.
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
