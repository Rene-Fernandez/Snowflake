"""
Fraud Detection & Risk Investigation: Streamlit in Snowflake app.

Runs natively inside Snowflake (FINTECH_PROD.GOLD), warehouse runtime, on
WH_ANALYTICS_L. No data leaves Snowflake.

IMPORTANT, how access control works here
  Streamlit in Snowflake warehouse-runtime apps run with the app OWNER's rights.
  CURRENT_ROLE() inside the app is the owner role (RL_STREAMLIT_APP), not the
  person looking at it. So every viewer sees the same data: whatever the masking
  and row access policies allow that owner role. The owner role is deliberately
  a masked-only role (it inherits RL_DATA_ANALYST and is NOT exempt from the
  policies), so card numbers are masked for everyone and no clear-text PII is
  reachable through the app. Per-persona RBAC (RL_ANALYST_NA sees only North
  America, etc.) is demonstrated in scripts/03_governance_demo.sql, not here.
  True per-viewer enforcement needs restricted caller's rights, which require
  the container runtime.

Needs Streamlit 1.35 or later (row selection in st.dataframe).
"""
import datetime as dt
import json

import pandas as pd
import streamlit as st
from snowflake.snowpark.context import get_active_session

DB = "FINTECH_PROD.GOLD"
# Cortex Search service over the fraud policy PDF (scripts/08_rag_cortex_search_setup.sql)
SEARCH_SERVICE = f"{DB}.FRAUD_POLICY_SEARCH_SERVICE"
POLICY_HITS = 4
FCT = f"{DB}.FCT_TRANSACTIONS"
DIM = f"{DB}.DIM_CUSTOMERS"

REGIONS = {
    "North America": ["US", "CA", "MX"],
    "Europe": ["DE", "ES", "FR", "GB"],
    "Rest of world": ["BR", "JP", "NG", "RU"],
}
DEFAULT_MODEL = "llama3.1-70b"
# Chat models offered in the sidebar. Availability depends on the account's region (and cross-region
# inference setting): if a model is not available, the app shows the real error and you can pick another.
# The full catalogue is `SHOW MODELS IN SNOWFLAKE.MODELS`; it also lists embedding/guard models.
MODEL_CHOICES = [
    "llama3.1-70b", "llama3.3-70b", "llama3.1-8b", "llama4-maverick", "mistral-large2",
    "claude-sonnet-4-5", "claude-haiku-4-5", "claude-opus-4-5",
    "openai-gpt-5-mini", "openai-gpt-4.1", "gemini-2.5-flash",
]
OTHER_MODEL = "Other (type a name)..."
TABLE_LIMIT = 500

st.set_page_config(page_title="Fraud Detection & Risk Investigation", layout="wide")


# --------------------------------------------------------------------------
# Data access
# --------------------------------------------------------------------------
def run(sql: str, params=None) -> pd.DataFrame:
    return get_active_session().sql(sql, params=params or []).to_pandas()


@st.cache_data(ttl=600, show_spinner=False)
def load_options() -> dict:
    """Filter choices come from the data, so they reflect what the owner role may see."""
    meta = run(
        f"""
        SELECT MIN(transaction_date) AS min_date, MAX(transaction_date) AS max_date,
               APPROX_PERCENTILE(IFF(status = 'COMPLETED', amount, NULL), 0.99) AS p99
        FROM {FCT}
        """
    ).iloc[0]
    return {
        "risk": run(f"SELECT DISTINCT risk_rating AS v FROM {FCT} ORDER BY 1")["V"].tolist(),
        "country": run(f"SELECT DISTINCT transaction_country AS v FROM {FCT} ORDER BY 1")["V"].tolist(),
        "category": run(f"SELECT DISTINCT merchant_category AS v FROM {FCT} ORDER BY 1")["V"].tolist(),
        "min_date": meta["MIN_DATE"],
        "max_date": meta["MAX_DATE"],
        "p99": 0.0 if pd.isna(meta["P99"]) else float(meta["P99"]),
        "role": run("SELECT CURRENT_ROLE() AS r")["R"].iloc[0],
    }


def in_clause(column: str, values: list):
    return f"{column} IN ({', '.join(['?'] * len(values))})", list(values)


def build_where(risk, countries, categories, start, end):
    parts, params = [], []
    for col, vals in (("f.risk_rating", risk), ("f.transaction_country", countries), ("f.merchant_category", categories)):
        sql, p = in_clause(col, vals)
        parts.append(sql)
        params += p
    parts.append("f.transaction_date BETWEEN ?::DATE AND ?::DATE")
    params += [str(start), str(end)]
    return " WHERE " + " AND ".join(parts), params


def load_kpis(where, params) -> pd.Series:
    return run(
        f"""
        SELECT
            COALESCE(SUM(IFF(f.status = 'COMPLETED', f.amount, 0)), 0)                              AS volume,
            COUNT_IF(f.status = 'COMPLETED')                                                        AS completed_txns,
            COUNT_IF(f.status = 'COMPLETED' AND f.is_fraud)                                         AS fraud_txns,
            COUNT_IF(f.status = 'COMPLETED' AND f.is_cross_border AND f.risk_rating = 'HIGH')       AS xb_high_risk
        FROM {FCT} f {where}
        """,
        params,
    ).iloc[0]


def load_suspicious(where, params, threshold):
    base = f"""
        FROM {FCT} f JOIN {DIM} d ON d.customer_id = f.customer_id
        {where} AND (d.is_elevated_risk OR f.amount >= ?)
    """
    p = params + [threshold]
    total = int(run(f"SELECT COUNT(*) AS n {base}", p)["N"].iloc[0])
    df = run(
        f"""
        SELECT f.transaction_id, f.transaction_ts, f.customer_id, f.card_number, f.merchant_name,
               f.merchant_category, f.channel, f.status, f.amount, f.transaction_country,
               f.customer_country, f.is_cross_border, f.is_fraud, f.risk_rating, d.is_elevated_risk
        {base}
        ORDER BY f.amount DESC, f.transaction_id
        LIMIT {TABLE_LIMIT}
        """,
        p,
    )
    return total, df


def load_customer_context(customer_id: str):
    profile = run(
        f"""
        SELECT customer_segment, risk_rating, kyc_status, credit_score, country AS home_country,
               is_elevated_risk, transaction_count, fraud_transaction_count
        FROM {DIM} WHERE customer_id = ?
        """,
        [customer_id],
    )
    baseline = run(
        f"""
        SELECT AVG(IFF(status = 'COMPLETED', amount, NULL))  AS avg_amount,
               MAX(IFF(status = 'COMPLETED', amount, NULL))  AS max_amount,
               COUNT(DISTINCT transaction_country)           AS countries_used
        FROM {FCT} WHERE customer_id = ?
        """,
        [customer_id],
    )
    return (profile.iloc[0] if len(profile) else None), (baseline.iloc[0] if len(baseline) else None)


# --------------------------------------------------------------------------
# Investigation logic
# --------------------------------------------------------------------------
def evidence(txn: pd.Series, profile, baseline) -> list:
    """Rule-based anomaly factors. Always available, with or without AI."""
    facts = []
    avg = float(baseline["AVG_AMOUNT"]) if baseline is not None and pd.notna(baseline["AVG_AMOUNT"]) else 0.0
    if avg > 0 and float(txn["AMOUNT"]) >= 3 * avg:
        facts.append(f"Amount ${float(txn['AMOUNT']):,.2f} is {float(txn['AMOUNT']) / avg:.1f}x the customer's average of ${avg:,.2f}.")
    if bool(txn["IS_CROSS_BORDER"]):
        facts.append(f"Cross-border: transaction in {txn['TRANSACTION_COUNTRY']}, customer lives in {txn['CUSTOMER_COUNTRY']}.")
    if bool(txn["IS_FRAUD"]):
        facts.append("This transaction is already flagged as fraud.")
    if profile is not None:
        if profile["RISK_RATING"] == "HIGH":
            facts.append("Customer risk rating is HIGH.")
        if profile["KYC_STATUS"] != "VERIFIED":
            facts.append(f"KYC status is {profile['KYC_STATUS']}.")
        if int(profile["FRAUD_TRANSACTION_COUNT"]) > 0:
            facts.append(f"Customer has {int(profile['FRAUD_TRANSACTION_COUNT'])} fraud-flagged transaction(s) on record.")
    return facts


def policy_queries(txn: pd.Series, profile, baseline) -> list:
    """One search per risk facet of the transaction: [(facet, query)].

    A single long query tends to be dominated by one facet (for example the cross-border limit) and
    misses others (step-up authentication, merchant category, KYC). Embeddings do not know that
    USD 6,200 is above USD 5,000, so each facet is asked as its own question and the results are merged.
    """
    avg = float(baseline["AVG_AMOUNT"]) if baseline is not None and pd.notna(baseline["AVG_AMOUNT"]) else 0.0
    amount = float(txn["AMOUNT"])
    where = "cross-border" if bool(txn["IS_CROSS_BORDER"]) else "domestic"
    queries = [
        ("transaction limits",
         f"{where} transaction limit for a {profile['CUSTOMER_SEGMENT']} customer, USD {amount:,.0f} "
         f"in {txn['TRANSACTION_COUNTRY']}"),
        ("step-up authentication",
         f"is step-up authentication required for a USD {amount:,.0f} payment ({txn['CHANNEL']} channel)"),
        ("merchant category",
         f"purchase of USD {amount:,.0f} at a {txn['MERCHANT_CATEGORY']} merchant, high-risk merchant category"),
    ]
    if profile["KYC_STATUS"] != "VERIFIED":
        queries.append(("KYC status", f"transaction restrictions when KYC status is {profile['KYC_STATUS']}"))
    if profile["RISK_RATING"] == "HIGH" or (avg > 0 and amount >= 3 * avg):
        queries.append(("risk rating / anomaly",
                        "customer with a HIGH risk rating or an amount far above the customer average"))
    if bool(txn["IS_FRAUD"]):
        queries.append(("card freeze", "how quickly must a card be frozen after confirmed fraud"))
    return queries


@st.cache_data(show_spinner=False, ttl=600)
def search_policy(query: str, limit: int = 2) -> list:
    """Retrieve policy chunks from the Cortex Search service. Returns [{chunk_id, chunk_text, score}]."""
    payload = json.dumps({"query": query, "columns": ["chunk_id", "chunk_text"], "limit": limit})
    raw = get_active_session().sql(
        "SELECT SNOWFLAKE.CORTEX.SEARCH_PREVIEW(?, ?) AS hits", params=[SEARCH_SERVICE, payload]
    ).collect()[0][0]
    hits = []
    for r in json.loads(raw).get("results", []):
        scores = r.get("@scores") or {}
        hits.append({
            "chunk_id": r.get("chunk_id"),
            "chunk_text": r.get("chunk_text", ""),
            "score": scores.get("cosine_similarity"),
        })
    return hits


def retrieve_policy(queries: list, per_query: int = 2, total: int = POLICY_HITS + 1) -> list:
    """Run every facet query, keep the best hits, drop duplicate chunks, order by relevance."""
    best = {}
    for facet, query in queries:
        for hit in search_policy(query, per_query):
            known = best.get(hit["chunk_id"])
            if known is None or (hit["score"] or 0) > (known["score"] or 0):
                best[hit["chunk_id"]] = {**hit, "facet": facet}
    ranked = sorted(best.values(), key=lambda h: h["score"] or 0, reverse=True)
    return ranked[:total]


def clause_title(chunk_text: str) -> str:
    """First markdown heading of a chunk, for example '3.1 Single-transaction limits by segment'.
    A chunk can hold several clauses; the others are counted."""
    heads = [ln.lstrip("# ").strip() for ln in chunk_text.splitlines() if ln.startswith("#")]
    if not heads:
        return chunk_text[:60]
    return heads[0] if len(heads) == 1 else f"{heads[0]} (+{len(heads) - 1} more in this chunk)"


def show_chunk(chunk_text: str) -> str:
    """Markdown headings inside a chunk become bold lines, so chunks do not render with huge titles."""
    return "\n".join(f"**{ln.lstrip('# ').strip()}**" if ln.startswith("#") else ln for ln in chunk_text.splitlines())


def build_prompt(txn: pd.Series, profile, baseline, clauses=None) -> str:
    """Behavioural facts only (no names, card numbers or other personal data), plus any retrieved policy clauses."""
    p, b = profile, baseline
    avg = float(b["AVG_AMOUNT"]) if b is not None and pd.notna(b["AVG_AMOUNT"]) else 0.0
    mx = float(b["MAX_AMOUNT"]) if b is not None and pd.notna(b["MAX_AMOUNT"]) else 0.0
    source = "facts and policy clauses" if clauses else "facts"
    cite = "When a policy clause applies, cite its clause number (for example 'clause 4.1') in the bullet.\n" if clauses else ""
    policy = ""
    if clauses:
        policy = "\nPolicy clauses retrieved from the compliance policy:\n" + "\n---\n".join(h["chunk_text"] for h in clauses)
    return (
        f"You are a fraud analyst assistant. Using ONLY the {source} below, write 3 short bullet points explaining "
        "why this card transaction looks anomalous, then one line with a recommended next step. Do not invent "
        "facts. This is decision support, not a verdict.\n"
        f"{cite}"
        f"Transaction: amount USD {float(txn['AMOUNT']):.2f}, merchant category {txn['MERCHANT_CATEGORY']}, "
        f"channel {txn['CHANNEL']}, status {txn['STATUS']}, transaction country {txn['TRANSACTION_COUNTRY']}, "
        f"customer home country {txn['CUSTOMER_COUNTRY']}, cross-border {bool(txn['IS_CROSS_BORDER'])}, "
        f"already flagged as fraud {bool(txn['IS_FRAUD'])}.\n"
        f"Customer: segment {p['CUSTOMER_SEGMENT']}, risk rating {p['RISK_RATING']}, KYC {p['KYC_STATUS']}, "
        f"credit score {p['CREDIT_SCORE']}, {int(p['TRANSACTION_COUNT'])} transactions, "
        f"{int(p['FRAUD_TRANSACTION_COUNT'])} flagged as fraud, elevated risk {bool(p['IS_ELEVATED_RISK'])}.\n"
        f"Customer baseline: average completed amount USD {avg:.2f}, largest USD {mx:.2f}, "
        f"used {int(b['COUNTRIES_USED'])} countries."
        f"{policy}"
    )


def ai_explain(model: str, prompt: str) -> str:
    row = get_active_session().sql("SELECT AI_COMPLETE(?, ?) AS explanation", params=[model, prompt]).collect()[0]
    text = str(row[0])
    try:  # AI_COMPLETE returns a JSON-encoded string ("...\n..."): decode it into plain text
        decoded = json.loads(text)
        if isinstance(decoded, str):
            text = decoded
    except ValueError:
        pass
    return text


def md(text) -> str:
    """Escape '$' so Streamlit does not treat two dollar amounts as a LaTeX formula."""
    return str(text).replace("$", r"\$")


# --------------------------------------------------------------------------
# UI
# --------------------------------------------------------------------------
opts = load_options()

if pd.isna(opts["min_date"]):
    st.error(
        f"No transactions are visible to role {opts['role']}. Check that the role has SELECT on "
        "FINTECH_PROD.GOLD and a row in GOV.REGION_ACCESS (terraform/streamlit.tf), then reload."
    )
    st.stop()

st.title("Fraud Detection & Risk Investigation")
st.caption("FINTECH_PROD.GOLD · live data · runs inside Snowflake")
st.info(
    f"This app runs with owner's rights as role **{opts['role']}**: every viewer sees the same data, "
    "with card numbers masked by the governance policies. Per-persona access control "
    "(RL_ANALYST_NA, RL_ANALYST_EU) is shown in the governance demo, not in this app."
)

with st.sidebar:
    st.header("Filters")
    risk = st.multiselect("Risk rating", opts["risk"], default=opts["risk"])
    regions = st.multiselect("Region", list(REGIONS), default=list(REGIONS))
    country_options = [c for r in regions for c in REGIONS[r] if c in opts["country"]]
    countries = st.multiselect(
        "Country", country_options, default=country_options, key=f"country_{'|'.join(sorted(regions))}"
    )
    categories = st.multiselect("Merchant category", opts["category"], default=opts["category"])
    window = st.date_input(
        "Date range", value=(opts["min_date"], opts["max_date"]),
        min_value=opts["min_date"], max_value=opts["max_date"],
    )
    threshold = st.number_input(
        "High-amount threshold (USD)", min_value=0.0, step=50.0,
        value=float(round(opts["p99"], -1)) if opts["p99"] else 400.0,
        help="Transactions at or above this amount are shown even for customers who are not elevated risk. Default: 99th percentile.",
    )
    st.divider()
    choice = st.selectbox(
        "AI model", MODEL_CHOICES + [OTHER_MODEL], index=MODEL_CHOICES.index(DEFAULT_MODEL),
        help="Model used by AI_COMPLETE. Not every model is available in every region.",
    )
    model = st.text_input("Model name", value=DEFAULT_MODEL).strip() if choice == OTHER_MODEL else choice

if not (risk and countries and categories):
    st.warning("Select at least one value in every filter.")
    st.stop()
if not isinstance(window, (tuple, list)) or len(window) != 2:
    st.warning("Pick both a start and an end date.")
    st.stop()

where, params = build_where(risk, countries, categories, window[0], window[1])

# KPI cards ---------------------------------------------------------------
kpi = load_kpis(where, params)
completed = int(kpi["COMPLETED_TXNS"])
fraud_rate = (int(kpi["FRAUD_TXNS"]) / completed * 100) if completed else 0.0
c1, c2, c3 = st.columns(3)
c1.metric("Total volume (completed)", f"${float(kpi['VOLUME']):,.0f}")
c2.metric("Flagged fraud rate", f"{fraud_rate:.2f}%", help="Fraud-flagged share of completed transactions.")
c3.metric("Cross-border high-risk txns", f"{int(kpi['XB_HIGH_RISK']):,}", help="Completed, cross-border, customer risk rating HIGH.")

# Suspicious transactions -------------------------------------------------
st.subheader("Suspicious transactions")
total, df = load_suspicious(where, params, threshold)
st.caption(
    f"Customer is elevated risk (HIGH rating or any fraud flag) or amount ≥ ${threshold:,.0f}. "
    f"Showing the top {min(total, TABLE_LIMIT):,} of {total:,} by amount. Select a row to investigate."
)
if df.empty:
    st.success("No transactions match the current filters.")
    st.stop()

event = st.dataframe(df, hide_index=True, on_select="rerun", selection_mode="single-row")
selected = event.selection.rows if event and event.selection else []

# AI Fraud Investigator ---------------------------------------------------
st.subheader("AI Fraud Investigator")
if not selected:
    st.caption("Select a transaction in the table above.")
    st.stop()

txn = df.iloc[selected[0]]
profile, baseline = load_customer_context(txn["CUSTOMER_ID"])
if profile is None or baseline is None:
    st.warning("No customer profile is visible for this transaction.")
    st.stop()

with st.container(border=True):
    left, right = st.columns([1, 1])
    with left:
        st.markdown(f"**Transaction** `{txn['TRANSACTION_ID']}`")
        st.write(md(
            f"${float(txn['AMOUNT']):,.2f} · {txn['MERCHANT_CATEGORY']} · {txn['CHANNEL']} · {txn['STATUS']}  \n"
            f"Card {txn['CARD_NUMBER']} · {txn['TRANSACTION_COUNTRY']} (home {txn['CUSTOMER_COUNTRY']})"
        ))
    with right:
        st.markdown(f"**Customer** `{txn['CUSTOMER_ID']}`")
        st.write(
            f"{profile['CUSTOMER_SEGMENT']} · risk {profile['RISK_RATING']} · KYC {profile['KYC_STATUS']}  \n"
            f"Credit score {profile['CREDIT_SCORE']} · {int(profile['TRANSACTION_COUNT'])} transactions · "
            f"{int(profile['FRAUD_TRANSACTION_COUNT'])} flagged"
        )

st.markdown("**Evidence**")
for fact in evidence(txn, profile, baseline) or ["No rule-based anomaly factors found."]:
    st.write(md(f"- {fact}"))

# Retrieval-augmented generation: the clauses of the policy PDF that match this transaction
policy_hits, policy_error = [], None
try:
    policy_hits = retrieve_policy(policy_queries(txn, profile, baseline))
except Exception as exc:  # noqa: BLE001 - the app still works without the search service
    policy_error = str(exc)

with st.expander("Retrieved Policy Clauses (RAG)", expanded=True):
    if policy_error:
        st.warning(f"Policy search is not available: {policy_error}")
        st.caption(
            "Run scripts/08_rag_cortex_search_setup.sql (make rag-setup) and terraform apply "
            "(USAGE on the search service) to enable it."
        )
    elif not policy_hits:
        st.write("No policy clause matched this transaction.")
    else:
        st.caption(
            f"Source: fintech_fraud_compliance_policy_2026.pdf, found with Cortex Search "
            f"({SEARCH_SERVICE.split('.')[-1]}). One search per risk facet of this transaction, merged and ranked."
        )
        for rank, hit in enumerate(policy_hits, start=1):
            score = f"{hit['score']:.2f}" if hit["score"] is not None else "n/a"
            st.markdown(md(f"**{rank}. Clause {clause_title(hit['chunk_text'])}**  \n"
                           f"`{hit['chunk_id']}` · relevance (cosine similarity) {score} · matched on: {hit['facet']}"))
            st.markdown(md(show_chunk(hit["chunk_text"])))
            if rank < len(policy_hits):
                st.divider()

key = f"ai_{txn['TRANSACTION_ID']}_{model}_{'rag' if policy_hits else 'norag'}"
if st.button("Explain with AI", type="primary"):
    with st.spinner("Asking the model..."):
        try:
            st.session_state[key] = ai_explain(model, build_prompt(txn, profile, baseline, policy_hits))
        except Exception as exc:  # noqa: BLE001 - show the real reason to the presenter
            st.session_state[key] = None
            st.error(f"AI_COMPLETE failed: {exc}")
            st.info(
                "AI functions can be restricted on trial accounts, need the SNOWFLAKE.CORTEX_USER database role, "
                "and each model is available only in some regions. The rule-based evidence above still applies."
            )
if st.session_state.get(key):
    st.markdown("**AI explanation**")
    st.write(md(st.session_state[key]))
    basis = "behavioural facts and the retrieved policy clauses" if policy_hits else "behavioural facts"
    st.caption(f"Model: {model}. Generated from {basis} only (no names or card numbers). Decision support, not a verdict.")
