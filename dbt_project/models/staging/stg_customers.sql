-- Cleansed customer profiles. One row per customer_id (latest load wins).
-- Sensitive columns are passed through unchanged; masking is applied by
-- tag-based masking policies in the GOV schema (governance phase).
with source as (

    select * from {{ source('bronze', 'customers_raw') }}

),

deduped as (

    select *
    from source
    qualify row_number() over (partition by customer_id order by _loaded_at desc, _source_row desc) = 1

)

select
    customer_id,
    initcap(trim(first_name))      as first_name,
    initcap(trim(last_name))       as last_name,
    lower(trim(email))             as email,
    trim(phone_number)             as phone_number,
    date_of_birth,
    trim(national_id)              as national_id,
    trim(address_line)             as address_line,
    trim(city)                     as city,
    upper(trim(state))             as state,
    trim(postal_code)              as postal_code,
    upper(trim(country))           as country,
    upper(trim(customer_segment))  as customer_segment,
    upper(trim(kyc_status))        as kyc_status,
    credit_score,
    annual_income,
    upper(trim(risk_rating))       as risk_rating,
    created_at,
    _loaded_at
from deduped
