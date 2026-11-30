-- Cleansed card transactions. One row per transaction_id (latest load wins).
with source as (

    select * from {{ source('bronze', 'transactions_raw') }}

),

deduped as (

    select *
    from source
    qualify row_number() over (partition by transaction_id order by _loaded_at desc, _source_row desc) = 1

)

select
    transaction_id,
    customer_id,
    card_number,
    trim(merchant_name)             as merchant_name,
    upper(trim(merchant_category))  as merchant_category,
    amount,
    upper(trim(currency))           as currency,
    transaction_ts,
    transaction_ts::date            as transaction_date,
    upper(trim(channel))            as channel,
    upper(trim(status))             as status,
    upper(trim(country))            as country,
    coalesce(is_fraud, false)       as is_fraud,
    _loaded_at
from deduped
