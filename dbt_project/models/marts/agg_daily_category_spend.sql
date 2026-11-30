-- Daily completed spend and fraud rate by merchant category.
select
    transaction_date,
    merchant_category,
    count(*)                                 as transaction_count,
    sum(amount)                              as total_amount,
    count_if(is_fraud)                       as fraud_count,
    count_if(is_fraud) / nullif(count(*), 0) as fraud_rate
from {{ ref('fct_transactions') }}
where status = 'COMPLETED'
group by transaction_date, merchant_category
