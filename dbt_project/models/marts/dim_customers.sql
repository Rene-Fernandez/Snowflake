-- Customer dimension enriched with transaction activity and a risk flag.
with customers as (

    select * from {{ ref('stg_customers') }}

),

activity as (

    select
        customer_id,
        count(*)                                                        as transaction_count,
        sum(case when status = 'COMPLETED' then amount else 0 end)      as total_spend,
        count_if(is_fraud)                                              as fraud_transaction_count,
        min(transaction_ts)                                             as first_transaction_at,
        max(transaction_ts)                                             as last_transaction_at
    from {{ ref('stg_transactions') }}
    group by customer_id

)

select
    c.*,
    coalesce(a.transaction_count, 0)        as transaction_count,
    coalesce(a.total_spend, 0)              as total_spend,
    coalesce(a.fraud_transaction_count, 0)  as fraud_transaction_count,
    a.first_transaction_at,
    a.last_transaction_at,
    (c.risk_rating = 'HIGH' or coalesce(a.fraud_transaction_count, 0) > 0) as is_elevated_risk
from customers c
left join activity a using (customer_id)
