#!/usr/bin/env python3
"""Generate mock Fintech data for the Snowflake demo.

Outputs (CSV with header) to data/raw/ at the repository root:
  - customers.csv     10,000 customer profiles
  - transactions.csv  100,000 card transactions linked to those customers

All values are synthetic. Card numbers and national IDs are fake and exist
only to give the masking and governance demos realistic sensitive columns.

Usage:
  pip install -r requirements.txt
  python scripts/generate_mock_data.py
  python scripts/generate_mock_data.py --customers 2000 --transactions 20000 --seed 7
"""

from __future__ import annotations

import argparse
from datetime import date, datetime, time, timedelta
from pathlib import Path

import numpy as np
import pandas as pd
from faker import Faker

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT_DIR = REPO_ROOT / "data" / "raw"

SEGMENTS = ["MASS_MARKET", "AFFLUENT", "PREMIUM", "SMALL_BUSINESS"]
SEGMENT_WEIGHTS = [0.55, 0.25, 0.08, 0.12]

KYC_STATUSES = ["VERIFIED", "PENDING", "EXPIRED", "REJECTED"]
KYC_WEIGHTS = [0.88, 0.07, 0.04, 0.01]

MERCHANT_CATEGORIES = [
    "GROCERY", "RESTAURANT", "FUEL", "TRAVEL", "ECOMMERCE", "ENTERTAINMENT",
    "HEALTHCARE", "UTILITIES", "ELECTRONICS", "FASHION", "TELECOM", "EDUCATION",
]
CATEGORY_WEIGHTS = [0.18, 0.15, 0.08, 0.07, 0.17, 0.06, 0.05, 0.06, 0.06, 0.07, 0.03, 0.02]

CHANNELS = ["POS", "ONLINE", "ATM", "MOBILE_WALLET"]
CHANNEL_WEIGHTS = [0.50, 0.30, 0.05, 0.15]

STATUSES = ["COMPLETED", "PENDING", "DECLINED", "REVERSED"]
STATUS_WEIGHTS = [0.93, 0.03, 0.035, 0.005]

FOREIGN_COUNTRIES = ["CA", "MX", "GB", "DE", "FR", "ES", "BR", "JP", "NG", "RU"]

FRAUD_RATE = 0.01
MERCHANT_POOL_SIZE = 600


def risk_rating(credit_score: int) -> str:
    if credit_score >= 740:
        return "LOW"
    if credit_score >= 670:
        return "MEDIUM"
    return "HIGH"


def generate_customers(fake: Faker, rng: np.random.Generator, n: int, end: date) -> pd.DataFrame:
    """Customers are created between 5 years and 1 year before `end`, so every
    transaction in the final 12 months happens after the customer exists."""
    created_from = datetime.combine(end - timedelta(days=5 * 365), time.min)
    created_to = datetime.combine(end - timedelta(days=365), time.min)

    segments = rng.choice(SEGMENTS, size=n, p=SEGMENT_WEIGHTS)
    kyc = rng.choice(KYC_STATUSES, size=n, p=KYC_WEIGHTS)
    credit_scores = np.clip(rng.normal(690, 80, size=n), 300, 850).astype(int)
    incomes = np.round(np.clip(rng.lognormal(mean=10.9, sigma=0.55, size=n), 12000, 900000), 2)

    rows = []
    for i in range(n):
        rows.append({
            "customer_id": f"CUST-{i + 1:07d}",
            "first_name": fake.first_name(),
            "last_name": fake.last_name(),
            "email": fake.unique.email(),
            "phone_number": fake.phone_number(),
            "date_of_birth": fake.date_of_birth(minimum_age=18, maximum_age=90).isoformat(),
            "national_id": fake.ssn(),
            "address_line": fake.street_address(),
            "city": fake.city(),
            "state": fake.state_abbr(),
            "postal_code": fake.postcode(),
            "country": "US",
            "customer_segment": segments[i],
            "kyc_status": kyc[i],
            "credit_score": int(credit_scores[i]),
            "annual_income": float(incomes[i]),
            "risk_rating": risk_rating(int(credit_scores[i])),
            "created_at": fake.date_time_between(
                start_date=created_from, end_date=created_to
            ).strftime("%Y-%m-%d %H:%M:%S"),
        })
    return pd.DataFrame(rows)


def generate_transactions(
    fake: Faker, rng: np.random.Generator, customers: pd.DataFrame, n: int, end: date
) -> pd.DataFrame:
    customer_ids = customers["customer_id"].to_numpy()

    # One to three cards per customer
    cards_per_customer = rng.integers(1, 4, size=len(customer_ids))
    cards = [
        [fake.credit_card_number() for _ in range(count)] for count in cards_per_customer
    ]

    # Merchant pool, each merchant fixed to one category
    merchant_names = [fake.company() for _ in range(MERCHANT_POOL_SIZE)]
    merchant_categories = rng.choice(
        MERCHANT_CATEGORIES, size=MERCHANT_POOL_SIZE, p=CATEGORY_WEIGHTS
    )

    customer_idx = rng.integers(0, len(customer_ids), size=n)
    merchant_idx = rng.integers(0, MERCHANT_POOL_SIZE, size=n)
    is_fraud = rng.random(size=n) < FRAUD_RATE

    amounts = np.round(np.clip(rng.lognormal(mean=3.4, sigma=1.1, size=n), 0.5, 5000), 2)
    amounts = np.where(is_fraud, np.round(np.clip(amounts * rng.uniform(3, 10, size=n), 1, 9500), 2), amounts)

    channels = rng.choice(CHANNELS, size=n, p=CHANNEL_WEIGHTS)
    channels = np.where(is_fraud, rng.choice(["ONLINE", "MOBILE_WALLET"], size=n), channels)

    statuses = rng.choice(STATUSES, size=n, p=STATUS_WEIGHTS)

    foreign = rng.random(size=n) < 0.06
    foreign = np.where(is_fraud, rng.random(size=n) < 0.6, foreign)
    foreign_pick = rng.choice(FOREIGN_COUNTRIES, size=n)
    countries = np.where(foreign, foreign_pick, "US")

    window_start = datetime.combine(end - timedelta(days=365), time.min)
    window_seconds = 365 * 24 * 3600
    offsets = rng.integers(0, window_seconds, size=n)

    rows = []
    for i in range(n):
        card_list = cards[customer_idx[i]]
        rows.append({
            "transaction_id": f"TXN-{i + 1:09d}",
            "customer_id": customer_ids[customer_idx[i]],
            "card_number": card_list[int(rng.integers(0, len(card_list)))],
            "merchant_name": merchant_names[merchant_idx[i]],
            "merchant_category": merchant_categories[merchant_idx[i]],
            "amount": float(amounts[i]),
            "currency": "USD",
            "transaction_ts": (window_start + timedelta(seconds=int(offsets[i]))).strftime("%Y-%m-%d %H:%M:%S"),
            "channel": channels[i],
            "status": statuses[i],
            "country": countries[i],
            "is_fraud": "true" if is_fraud[i] else "false",
        })
    df = pd.DataFrame(rows)
    return df.sort_values("transaction_ts").reset_index(drop=True)


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate mock Fintech CSV data.")
    parser.add_argument("--customers", type=int, default=10_000)
    parser.add_argument("--transactions", type=int, default=100_000)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--end-date", type=date.fromisoformat, default=date.today(),
                        help="Last day of the transaction window (YYYY-MM-DD). Default: today.")
    parser.add_argument("--output-dir", type=Path, default=DEFAULT_OUTPUT_DIR)
    args = parser.parse_args()

    Faker.seed(args.seed)
    fake = Faker("en_US")
    rng = np.random.default_rng(args.seed)

    args.output_dir.mkdir(parents=True, exist_ok=True)

    customers = generate_customers(fake, rng, args.customers, args.end_date)
    transactions = generate_transactions(fake, rng, customers, args.transactions, args.end_date)

    customers_path = args.output_dir / "customers.csv"
    transactions_path = args.output_dir / "transactions.csv"
    customers.to_csv(customers_path, index=False)
    transactions.to_csv(transactions_path, index=False)

    print(f"Wrote {len(customers):,} rows to {customers_path}")
    print(f"Wrote {len(transactions):,} rows to {transactions_path}")
    print(f"Fraud rate: {(transactions['is_fraud'] == 'true').mean():.2%}")


if __name__ == "__main__":
    main()
