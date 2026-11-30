-- Risk rollup by segment and risk rating.
select
    customer_segment,
    risk_rating,
    count(*)                         as customer_count,
    avg(credit_score)                as avg_credit_score,
    sum(total_spend)                 as total_spend,
    sum(fraud_transaction_count)     as fraud_transaction_count,
    count_if(is_elevated_risk)       as elevated_risk_customers
from {{ ref('dim_customers') }}
group by customer_segment, risk_rating
