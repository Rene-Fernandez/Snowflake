#!/usr/bin/env python3
"""
Benchmark: how MCP tool granularity affects agent cost and correctness.

Two tool interfaces over the same live Snowflake data (FINTECH_PROD):

  Condition A - granular 1:1 wrapper over BRONZE (7 tools). The agent discovers
                the schema, threads customer IDs between calls and writes its
                own joins and status filters.
  Condition B - consolidated intent interface over GOLD (2 tools). A semantic
                catalog plus one structured query tool; customer names are
                resolved server-side.

Modes
  sim  (default when ANTHROPIC_API_KEY is not set)
       Deterministic tool-call scripts replace the LLM. Every tool call really
       executes against Snowflake, and tokens are counted with tiktoken
       (cl100k_base). This measures the INTERFACE: call counts, payload sizes,
       context growth and Snowflake time. It does not measure model behaviour:
       the SQL in condition A is scripted, so accuracy there reflects the
       scripted assumptions ("careful" vs "naive" policy), not what an LLM does.
  llm  (used when ANTHROPIC_API_KEY is set)
       A real tool-use loop against the Anthropic Messages API. Tool results
       (synthetic demo data) are sent to the API. Token counts come from the API.

Connection: key-pair auth from .env / environment (SNOWFLAKE_ACCOUNT,
SNOWFLAKE_USER, SNOWFLAKE_PRIVATE_KEY_PATH). Nothing secret is stored here.

Run from the repository root:
    .venv/bin/python scripts/benchmark_mcp_interfaces.py [--repeats 3] [--only Q1,Q6]
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import platform
import re
import statistics
import sys
import time
import urllib.request
from decimal import Decimal
from pathlib import Path

import snowflake.connector
import tiktoken
import yaml
from cryptography.hazmat.primitives import serialization

ROOT = Path(__file__).resolve().parent.parent
DB = "FINTECH_PROD"
RESULTS_MD = ROOT / "scripts" / "mcp_benchmark_results.md"
BRONZE_TABLES = {"CUSTOMERS_RAW", "TRANSACTIONS_RAW"}

SYSTEM_PROMPT = (
    "You are a Fintech data analyst agent. Answer the user's question using the "
    "available tools. Be precise with numbers. Finish with a single line "
    "'FINAL_ANSWER: <json>' in the requested format."
)

ENC = tiktoken.get_encoding("cl100k_base")


def tok(text: str) -> int:
    return len(ENC.encode(text))


def dumps(obj) -> str:
    return json.dumps(obj, separators=(",", ":"), default=str)


class ToolError(Exception):
    pass


# --------------------------------------------------------------------------
# Environment and Snowflake access
# --------------------------------------------------------------------------
def load_env(path: Path) -> None:
    if not path.exists():
        return
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))


def jv(v):
    if isinstance(v, Decimal):
        return int(v) if v == v.to_integral_value() else float(v)
    if isinstance(v, (dt.datetime, dt.date)):
        return str(v)
    return v


class SF:
    """Thin Snowflake wrapper that logs every statement's client-side time."""

    def __init__(self, role: str, warehouse: str):
        key_path = os.path.expanduser(os.environ["SNOWFLAKE_PRIVATE_KEY_PATH"])
        with open(key_path, "rb") as f:
            pk = serialization.load_pem_private_key(f.read(), password=None)
        der = pk.private_bytes(
            serialization.Encoding.DER,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
        self.conn = snowflake.connector.connect(
            account=os.environ["SNOWFLAKE_ACCOUNT"],
            user=os.environ["SNOWFLAKE_USER"],
            private_key=der,
            role=role,
            warehouse=warehouse,
            database=DB,
            schema="BRONZE",
            session_parameters={
                "QUERY_TAG": "mcp_interface_benchmark",
                "USE_CACHED_RESULT": False,  # every call does real work
                "STATEMENT_TIMEOUT_IN_SECONDS": 120,
            },
        )
        self.warehouse = warehouse
        self.log = []  # (query_id, client_ms)
        self.query("USE SECONDARY ROLES NONE")

    def query(self, sql, params=None, max_rows=None):
        cur = self.conn.cursor()
        t0 = time.perf_counter()
        try:
            cur.execute(sql, params or None)
            cols = [d[0] for d in cur.description] if cur.description else []
            rows = (cur.fetchmany(max_rows + 1) if max_rows else cur.fetchall()) if cols else []
        finally:
            ms = (time.perf_counter() - t0) * 1000
            self.log.append((cur.sfqid, ms))
        return cols, rows

    def records(self, sql, params=None, max_rows=None):
        cols, rows = self.query(sql, params, max_rows)
        return cols, [dict(zip(cols, [jv(x) for x in r])) for r in rows]

    def server_times(self, qids):
        """TOTAL_ELAPSED_TIME (ms) per query id, from this session's history."""
        try:
            _, rows = self.query(
                "SELECT QUERY_ID, TOTAL_ELAPSED_TIME FROM TABLE("
                "INFORMATION_SCHEMA.QUERY_HISTORY_BY_SESSION(RESULT_LIMIT=>10000))"
            )
        except Exception:
            return {}
        wanted = set(qids)
        return {q: float(t) for q, t in rows if q in wanted}


# --------------------------------------------------------------------------
# Condition A: granular BRONZE wrapper (7 tools)
# --------------------------------------------------------------------------
IDENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
FORBIDDEN = re.compile(
    r"\b(insert|update|delete|merge|drop|create|alter|grant|revoke|call|copy|put|get|truncate|use)\b",
    re.I,
)
OUT_OF_SCOPE = re.compile(r"\b(silver|gold|gov|ops|information_schema)\b|\bFINTECH_(DEV|CLONE)", re.I)


def table_name(raw: str) -> str:
    name = raw.split(".")[-1].upper()
    if name not in BRONZE_TABLES:
        raise ToolError("Only BRONZE.CUSTOMERS_RAW and BRONZE.TRANSACTIONS_RAW are exposed.")
    return name


def build_tools_a(sf: SF):
    def list_schemas():
        _, rows = sf.query(f"SELECT SCHEMA_NAME FROM {DB}.INFORMATION_SCHEMA.SCHEMATA ORDER BY 1")
        return {"schemas": [r[0] for r in rows if r[0] == "BRONZE"]}

    def list_tables(schema_name):
        if schema_name.upper() != "BRONZE":
            raise ToolError("Only schema BRONZE is exposed.")
        _, rows = sf.records(
            f"SELECT TABLE_NAME, ROW_COUNT, COMMENT FROM {DB}.INFORMATION_SCHEMA.TABLES "
            "WHERE TABLE_SCHEMA='BRONZE' ORDER BY 1"
        )
        return {"tables": [{"name": r["TABLE_NAME"], "rows": r["ROW_COUNT"], "comment": r["COMMENT"]} for r in rows]}

    def get_table_ddl(table_name_):
        t = table_name(table_name_)
        try:
            _, rows = sf.query(f"SELECT GET_DDL('TABLE','{DB}.BRONZE.{t}')")
            return {"ddl": rows[0][0]}
        except Exception:
            _, rows = sf.query(
                f"SELECT COLUMN_NAME, DATA_TYPE FROM {DB}.INFORMATION_SCHEMA.COLUMNS "
                "WHERE TABLE_SCHEMA='BRONZE' AND TABLE_NAME=%s ORDER BY ORDINAL_POSITION",
                (t,),
            )
            return {"ddl": "\n".join(f"{c} {d}" for c, d in rows)}

    def get_column_distinct_values(table_name_, column_name, limit=50):
        t = table_name(table_name_)
        if not IDENT.match(column_name):
            raise ToolError("Invalid column name.")
        limit = max(1, min(int(limit), 200))
        _, rows = sf.query(
            f"SELECT DISTINCT {column_name} FROM {DB}.BRONZE.{t} ORDER BY 1 LIMIT {limit + 1}"
        )
        vals = [jv(r[0]) for r in rows]
        return {"values": vals[:limit], "truncated": len(vals) > limit}

    def find_customer_uuid_by_name(first_name, last_name):
        _, rows = sf.records(
            f"SELECT CUSTOMER_ID, FIRST_NAME, LAST_NAME, CUSTOMER_SEGMENT, COUNTRY, CITY "
            f"FROM {DB}.BRONZE.CUSTOMERS_RAW "
            "WHERE LOWER(FIRST_NAME)=LOWER(%s) AND LOWER(LAST_NAME)=LOWER(%s) ORDER BY CUSTOMER_ID",
            (first_name, last_name),
        )
        return {"matches": rows}

    def preview_table_rows(table_name_, n=5):
        t = table_name(table_name_)
        n = max(1, min(int(n), 20))
        cols, rows = sf.records(f"SELECT * FROM {DB}.BRONZE.{t} LIMIT {n}")
        return {"columns": cols, "rows": rows}

    def execute_bronze_sql(sql, max_rows=200):
        s = sql.strip().rstrip(";").strip()
        if not re.match(r"^(select|with)\b", s, re.I) or ";" in s:
            raise ToolError("Only a single SELECT/WITH statement is allowed.")
        if FORBIDDEN.search(s) or OUT_OF_SCOPE.search(s.replace("BRONZE.", "")):
            raise ToolError("Statement touches objects outside BRONZE or is not read-only.")
        max_rows = max(1, min(int(max_rows), 200))
        try:
            cols, rows = sf.records(s, max_rows=max_rows)
        except snowflake.connector.errors.Error as e:
            raise ToolError(str(e).splitlines()[0][:300])
        return {"columns": cols, "rows": rows[:max_rows], "row_count": len(rows[:max_rows]), "truncated": len(rows) > max_rows}

    return {
        "list_schemas": list_schemas,
        "list_tables": list_tables,
        "get_table_ddl": lambda table_name: get_table_ddl(table_name),
        "get_column_distinct_values": lambda table_name, column_name, limit=50: get_column_distinct_values(table_name, column_name, limit),
        "find_customer_uuid_by_name": find_customer_uuid_by_name,
        "preview_table_rows": lambda table_name, n=5: preview_table_rows(table_name, n),
        "execute_bronze_sql": execute_bronze_sql,
    }


def schema(name, desc, props, required):
    return {"name": name, "description": desc,
            "input_schema": {"type": "object", "properties": props, "required": required}}


S = {"type": "string"}
TOOL_SCHEMAS_A = [
    schema("list_schemas", "List the schemas you can query in the FINTECH_PROD database.", {}, []),
    schema("list_tables", "List tables in a schema with row counts.", {"schema_name": S}, ["schema_name"]),
    schema("get_table_ddl", "Return the CREATE TABLE DDL of a table (columns and types).", {"table_name": S}, ["table_name"]),
    schema("get_column_distinct_values", "Return distinct values of one column (up to limit, default 50).",
           {"table_name": S, "column_name": S, "limit": {"type": "integer"}}, ["table_name", "column_name"]),
    schema("find_customer_uuid_by_name", "Find customer IDs by first and last name (case-insensitive exact match). May return several customers.",
           {"first_name": S, "last_name": S}, ["first_name", "last_name"]),
    schema("preview_table_rows", "Return the first n rows of a table (default 5, max 20).",
           {"table_name": S, "n": {"type": "integer"}}, ["table_name"]),
    schema("execute_bronze_sql", "Run one read-only Snowflake SELECT/WITH over the BRONZE tables (max 200 rows returned).",
           {"sql": S, "max_rows": {"type": "integer"}}, ["sql"]),
]


# --------------------------------------------------------------------------
# Condition B: consolidated GOLD mart interface (2 tools)
# --------------------------------------------------------------------------
FCT = f"{DB}.GOLD.FCT_TRANSACTIONS"
DIM = f"{DB}.GOLD.DIM_CUSTOMERS"
DONE = "f.status='COMPLETED'"

FCT_METRICS = {
    "net_revenue": ("Sum of amount over COMPLETED transactions (USD).", f"SUM(IFF({DONE}, f.amount, 0))"),
    "completed_txn_count": ("Number of COMPLETED transactions.", f"COUNT_IF({DONE})"),
    "txn_count": ("Number of transactions of any status.", "COUNT(*)"),
    "avg_completed_ticket": ("Mean amount of COMPLETED transactions.", f"AVG(IFF({DONE}, f.amount, NULL))"),
    "max_completed_txn": ("Largest COMPLETED transaction amount.", f"MAX(IFF({DONE}, f.amount, NULL))"),
    "fraud_rate_completed": ("Fraud-flagged share of COMPLETED transactions.",
                             f"COUNT_IF({DONE} AND f.is_fraud)/NULLIF(COUNT_IF({DONE}),0)"),
    "active_customers": ("Distinct customers with a COMPLETED transaction.", f"COUNT(DISTINCT IFF({DONE}, f.customer_id, NULL))"),
    "cross_border_revenue_share": ("Share of net revenue from cross-border transactions (transaction country != customer country).",
                                   f"SUM(IFF({DONE} AND f.is_cross_border, f.amount, 0))/NULLIF(SUM(IFF({DONE}, f.amount, 0)),0)"),
}
DIM_METRICS = {
    "customer_count": ("Number of customers.", "COUNT(*)"),
    "elevated_risk_customers": ("Customers flagged is_elevated_risk (rating HIGH or at least one fraud-flagged transaction of any status).", "COUNT_IF(d.is_elevated_risk)"),
    "total_completed_spend": ("Sum of COMPLETED spend per customer (dim_customers.total_spend).", "SUM(d.total_spend)"),
    "avg_credit_score": ("Mean credit score.", "AVG(d.credit_score)"),
}
FCT_DIMS = {
    "customer_segment": "f.customer_segment", "risk_rating": "f.risk_rating",
    "merchant_category": "f.merchant_category", "channel": "f.channel", "status": "f.status",
    "transaction_country": "f.transaction_country", "customer_country": "f.customer_country",
    "is_cross_border": "f.is_cross_border", "month": "TO_CHAR(f.transaction_date,'YYYY-MM')",
}
DIM_DIMS = {
    "customer_segment": "d.customer_segment", "risk_rating": "d.risk_rating",
    "country": "d.country", "kyc_status": "d.kyc_status",
}


class GoldInterface:
    def __init__(self, sf: SF):
        self.sf = sf
        self._catalog = None

    # -- server-side catalog (built once, like a cached MCP server would) --
    def build_catalog(self):
        values = {}
        for dim, col, tbl in [
            ("customer_segment", "customer_segment", "DIM_CUSTOMERS"), ("risk_rating", "risk_rating", "DIM_CUSTOMERS"),
            ("kyc_status", "kyc_status", "DIM_CUSTOMERS"), ("merchant_category", "merchant_category", "FCT_TRANSACTIONS"),
            ("channel", "channel", "FCT_TRANSACTIONS"), ("status", "status", "FCT_TRANSACTIONS"),
            ("transaction_country", "transaction_country", "FCT_TRANSACTIONS"),
        ]:
            _, rows = self.sf.query(f"SELECT DISTINCT {col} FROM {DB}.GOLD.{tbl} ORDER BY 1")
            values[dim] = [r[0] for r in rows]
        marts = yaml.safe_load((ROOT / "dbt_project/models/marts/_marts.yml").read_text())
        models = {m["name"]: m.get("description", "") for m in marts["models"]}
        self._catalog = {
            "models": models,
            "metrics_on_transactions": {k: v[0] for k, v in FCT_METRICS.items()},
            "metrics_on_customers": {k: v[0] for k, v in DIM_METRICS.items()},
            "special": {"customer_retention": "Pass retention={cohort_from,cohort_to,retained_from,retained_to} (inclusive dates): share of customers with a COMPLETED transaction in the cohort window who also have one in the retained window."},
            "dimensions": {
                "transactions": {**values_subset(values, ["customer_segment", "risk_rating", "merchant_category", "channel", "status", "transaction_country"]),
                                 "customer_country": "same codes as transaction_country", "is_cross_border": [True, False], "month": "YYYY-MM"},
                "customers": {**values_subset(values, ["customer_segment", "risk_rating", "kyc_status"]), "country": "ISO-2 codes", "customer": "group by customer name (returns customer, customer_ref)"},
            },
            "filters": "filters={dimension: value|[values]}; date_from/date_to (YYYY-MM-DD, inclusive) on transactions; customer={first_name,last_name,customer_segment?} resolves a customer by name server-side.",
            "rules": [
                "Revenue and spend metrics count COMPLETED transactions only (DECLINED, PENDING and REVERSED are excluded).",
                "elevated_risk = rating HIGH or at least one fraud-flagged transaction (any status).",
                "A call uses either transaction metrics or customer metrics, not both.",
            ],
        }

    def get_fintech_semantic_catalog(self):
        if self._catalog is None:
            self.build_catalog()
        return self._catalog

    # -- structured query tool --
    def query_fintech_gold_mart(self, metrics=None, group_by=None, filters=None, customer=None,
                                retention=None, order_by=None, order="desc", limit=100):
        limit = max(1, min(int(limit), 200))
        if retention:
            keys = ("cohort_from", "cohort_to", "retained_from", "retained_to")
            if not all(k in retention for k in keys):
                raise ToolError("retention needs " + ",".join(keys))
            sql = (
                f"WITH c AS (SELECT DISTINCT customer_id FROM {FCT} f WHERE {DONE} AND transaction_date BETWEEN %s AND %s), "
                f"r AS (SELECT DISTINCT customer_id FROM {FCT} f WHERE {DONE} AND transaction_date BETWEEN %s AND %s) "
                'SELECT COUNT(*) AS "cohort_customers", COUNT_IF(r.customer_id IS NOT NULL) AS "retained_customers", '
                'ROUND(COUNT_IF(r.customer_id IS NOT NULL)/NULLIF(COUNT(*),0),4) AS "retention_rate" '
                "FROM c LEFT JOIN r ON c.customer_id=r.customer_id"
            )
            return self._run(sql, [retention[k] for k in keys], limit)

        metrics = metrics or []
        if not metrics:
            raise ToolError("metrics is required (see catalog).")
        if all(m in FCT_METRICS for m in metrics):
            src, mdefs, dims, alias = FCT, FCT_METRICS, FCT_DIMS, "f"
        elif all(m in DIM_METRICS for m in metrics):
            src, mdefs, dims, alias = DIM, DIM_METRICS, DIM_DIMS, "d"
        else:
            unknown = [m for m in metrics if m not in FCT_METRICS and m not in DIM_METRICS]
            if unknown:
                raise ToolError(f"Unknown metric(s): {unknown}. See catalog.")
            raise ToolError("Cannot mix transaction metrics and customer metrics in one call.")

        select, group_exprs, params, where = [], [], [], []
        for g in group_by or []:
            if g == "customer" and alias == "d":
                select += ['d.first_name || \' \' || d.last_name AS "customer"', 'd.customer_id AS "customer_ref"']
                group_exprs += ["1", "2"]
            elif g in dims:
                select.append(f'{dims[g]} AS "{g}"')
                group_exprs.append(str(len(select)))
            else:
                raise ToolError(f"Unknown group_by '{g}'.")
        for m in metrics:
            select.append(f'{mdefs[m][1]} AS "{m}"')

        for k, v in (filters or {}).items():
            if k in ("date_from", "date_to"):
                if alias != "f":
                    raise ToolError("Date filters apply to transaction metrics only.")
                where.append(f"f.transaction_date {'>=' if k == 'date_from' else '<='} %s")
                params.append(v)
            elif k in dims:
                vals = v if isinstance(v, list) else [v]
                where.append(f"{dims[k]} IN ({','.join(['%s'] * len(vals))})")
                params += vals
            else:
                raise ToolError(f"Unknown filter '{k}'.")

        if customer:
            if alias != "f":
                raise ToolError("customer lookup applies to transaction metrics.")
            cid = self._resolve_customer(customer)
            where.append("f.customer_id = %s")
            params.append(cid)

        sql = f"SELECT {', '.join(select)} FROM {src} {alias}"
        if where:
            sql += " WHERE " + " AND ".join(where)
        if group_exprs:
            sql += " GROUP BY " + ", ".join(group_exprs)
            ob = order_by if order_by in metrics else metrics[0]
            direction = "ASC" if str(order).lower() == "asc" else "DESC"
            ties = ", ".join(group_exprs)
            sql += f' ORDER BY "{ob}" {direction}, {ties}'
        return self._run(sql, params, limit)

    def _resolve_customer(self, c):
        first, last = c.get("first_name"), c.get("last_name")
        if not first or not last:
            raise ToolError("customer needs first_name and last_name.")
        sql = (f"SELECT customer_id, customer_segment, country, city, transaction_count FROM {DIM} "
               "WHERE LOWER(first_name)=LOWER(%s) AND LOWER(last_name)=LOWER(%s)")
        params = [first, last]
        if c.get("customer_segment"):
            sql += " AND customer_segment=%s"
            params.append(str(c["customer_segment"]).upper())
        sql += " ORDER BY customer_id"
        _, rows = self.sf.records(sql, params)
        if not rows:
            raise ToolError("No customer matches that name.")
        if len(rows) > 1:
            raise AmbiguousCustomer({
                "status": "ambiguous",
                "message": f"{len(rows)} customers match; add customer_segment (or another attribute) to disambiguate.",
                "candidates": [{k: r[k.upper()] for k in ("customer_segment", "country", "city", "transaction_count")} for r in rows[:10]],
            })
        return rows[0]["CUSTOMER_ID"]

    def _run(self, sql, params, limit):
        try:
            cols, rows = self.sf.records(sql + f" LIMIT {limit}" if "LIMIT" not in sql else sql, params)
        except snowflake.connector.errors.Error as e:
            raise ToolError(str(e).splitlines()[0][:300])
        self.last_sql = sql % tuple(repr(p) for p in params) if params else sql
        out_rows = [{k.lower(): v for k, v in r.items()} for r in rows]
        return {"columns": [c.lower() for c in cols], "rows": out_rows, "row_count": len(out_rows)}


class AmbiguousCustomer(Exception):
    def __init__(self, payload):
        self.payload = payload


def values_subset(values, keys):
    return {k: values[k] for k in keys}


METRIC_ENUM = sorted(list(FCT_METRICS) + list(DIM_METRICS))
TOOL_SCHEMAS_B = [
    schema("get_fintech_semantic_catalog",
           "Return the GOLD semantic catalog: metric definitions, valid dimensions and filter values, and business rules (e.g. which statuses count as revenue). Call this first.",
           {}, []),
    schema("query_fintech_gold_mart",
           "Query GOLD marts by metric. Resolves customer names server-side (no IDs needed). Returns tabular rows.",
           {
               "metrics": {"type": "array", "items": {"type": "string", "enum": METRIC_ENUM}},
               "group_by": {"type": "array", "items": {"type": "string"}},
               "filters": {"type": "object"},
               "customer": {"type": "object", "properties": {"first_name": S, "last_name": S, "customer_segment": S}},
               "retention": {"type": "object"},
               "order_by": S, "order": {"type": "string", "enum": ["asc", "desc"]}, "limit": {"type": "integer"},
           }, []),
]


# --------------------------------------------------------------------------
# One agent run = one conversation; records every tool call and token count
# --------------------------------------------------------------------------
class Run:
    def __init__(self, sf: SF, cond: str, prompt: str, tools: dict, schemas: list):
        self.sf, self.cond, self.prompt, self.tools, self.schemas = sf, cond, prompt, tools, schemas
        self.calls, self.sql, self.t0 = [], [], time.perf_counter()
        self.api_in = self.api_out = None  # set in llm mode

    def call(self, name, args):
        start = len(self.sf.log)
        t0 = time.perf_counter()
        try:
            out = self.tools[name](**args)
        except ToolError as e:
            out = {"error": str(e)}
        except AmbiguousCustomer as e:
            out = e.payload
        except TypeError as e:
            out = {"error": f"bad arguments: {e}"}
        wall = (time.perf_counter() - t0) * 1000
        text = dumps(out)
        entries = self.sf.log[start:]
        self.calls.append({
            "tool": name, "args": args, "result": out, "result_tokens": tok(text),
            "result_bytes": len(text.encode()), "use_tokens": tok(dumps({"name": name, "input": args})),
            "wall_ms": wall, "sf_client_ms": sum(ms for _, ms in entries), "qids": [q for q, _ in entries],
        })
        return out

    def finish(self, final_text):
        base = tok(SYSTEM_PROMPT) + tok(dumps(self.schemas)) + tok(self.prompt)
        ctx, total_in = base, 0
        for c in self.calls:
            total_in += ctx
            ctx += c["use_tokens"] + c["result_tokens"]
        total_in += ctx
        out_tokens = sum(c["use_tokens"] for c in self.calls) + tok(final_text)
        return {
            "calls": len(self.calls),
            "input_tokens": self.api_in if self.api_in is not None else total_in,
            "output_tokens": self.api_out if self.api_out is not None else out_tokens,
            "result_tokens": sum(c["result_tokens"] for c in self.calls),
            "result_kb": sum(c["result_bytes"] for c in self.calls) / 1024,
            "base_tokens": base,
            "wall_ms": (time.perf_counter() - self.t0) * 1000,
            "sf_client_ms": sum(c["sf_client_ms"] for c in self.calls),
            "qids": [q for c in self.calls for q in c["qids"]],
            "sequence": [c["tool"] for c in self.calls],
            "biggest": max(self.calls, key=lambda c: c["result_tokens"]) if self.calls else None,
        }


def rows_of(out):
    return None if not isinstance(out, dict) or "error" in out else [{k.lower(): v for k, v in r.items()} for r in out.get("rows", [])]


# --------------------------------------------------------------------------
# Questions: reference SQL, answer extraction, scripted agents (sim mode)
# --------------------------------------------------------------------------
H1 = ("2026-01-01", "2026-06-30")
H2 = ("2026-07-01", "2026-12-31")
T = f"{DB}.BRONZE.TRANSACTIONS_RAW"
C = f"{DB}.BRONZE.CUSTOMERS_RAW"
OK = "UPPER(TRIM(t.STATUS))='COMPLETED'"


def q_defs(P):
    f1, l1 = P["unique_name"]
    f2, l2 = P["ambiguous_name"]
    seg = "AFFLUENT"
    qs = []

    def add(**kw):
        qs.append(kw)

    # Q1 ---------------------------------------------------------------
    add(id="Q1", title="Net revenue by customer segment",
        text="What is the net revenue per customer segment?",
        fmt='{"<SEGMENT>": <net_revenue_usd>, ...}',
        gt_sql=f"SELECT UPPER(TRIM(c.CUSTOMER_SEGMENT)) AS CUSTOMER_SEGMENT, SUM(t.AMOUNT) AS NET_REVENUE FROM {T} t JOIN {C} c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE {OK} GROUP BY 1 ORDER BY 1",
        extract=lambda r: {x["customer_segment"]: x["net_revenue"] for x in r}, tol=0.01)
    # Q2 ---------------------------------------------------------------
    add(id="Q2", title="Customer retention H1 to H2 2026",
        text="Of the customers who made a completed transaction in H1 2026 (Jan-Jun), what share also made one in H2 2026 (Jul-Dec)?",
        fmt='{"cohort": <int>, "retained": <int>, "rate": <share 0-1, 4 decimals>}',
        gt_sql=(f"WITH c AS (SELECT DISTINCT t.CUSTOMER_ID FROM {T} t WHERE {OK} AND t.TRANSACTION_TS::DATE BETWEEN '{H1[0]}' AND '{H1[1]}'), "
                f"r AS (SELECT DISTINCT t.CUSTOMER_ID FROM {T} t WHERE {OK} AND t.TRANSACTION_TS::DATE BETWEEN '{H2[0]}' AND '{H2[1]}') "
                "SELECT COUNT(*) AS COHORT_CUSTOMERS, COUNT_IF(r.CUSTOMER_ID IS NOT NULL) AS RETAINED_CUSTOMERS FROM c LEFT JOIN r ON c.CUSTOMER_ID=r.CUSTOMER_ID"),
        extract=lambda r: {"cohort": r[0]["cohort_customers"], "retained": r[0]["retained_customers"],
                           "rate": round(r[0]["retained_customers"] / r[0]["cohort_customers"], 4)}, tol=0.0006)
    # Q3 ---------------------------------------------------------------
    add(id="Q3", title="Median completed ticket by channel (not in B's catalog)",
        text="What is the median completed transaction amount per channel?",
        fmt='{"<CHANNEL>": <median_usd>, ...}',
        gt_sql=f"SELECT UPPER(TRIM(t.CHANNEL)) AS CHANNEL, MEDIAN(t.AMOUNT) AS MEDIAN_TICKET FROM {T} t WHERE {OK} GROUP BY 1 ORDER BY 1",
        extract=lambda r: {x["channel"]: round(float(x["median_ticket"]), 2) for x in r}, tol=0.01)
    # Q4 ---------------------------------------------------------------
    add(id="Q4", title="Cross-border share of net revenue",
        text="What share of net revenue comes from cross-border transactions (transaction country different from the customer's country)?",
        fmt='{"share": <0-1, 4 decimals>}',
        gt_sql=(f"SELECT ROUND(SUM(IFF(UPPER(TRIM(t.COUNTRY))<>UPPER(TRIM(c.COUNTRY)), t.AMOUNT, 0))/SUM(t.AMOUNT), 4) AS CROSS_BORDER_REVENUE_SHARE "
                f"FROM {T} t JOIN {C} c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE {OK}"),
        extract=lambda r: {"share": round(float(r[0]["cross_border_revenue_share"]), 4)}, tol=0.0006)
    # Q5 ---------------------------------------------------------------
    add(id="Q5", title="Elevated-risk customers by segment",
        text="How many elevated-risk customers are there in each customer segment?",
        fmt='{"<SEGMENT>": <count>, ...}',
        gt_sql=(f"SELECT UPPER(TRIM(c.CUSTOMER_SEGMENT)) AS CUSTOMER_SEGMENT, COUNT(*) AS ELEVATED_RISK_CUSTOMERS FROM {C} c "
                f"WHERE UPPER(TRIM(c.RISK_RATING))='HIGH' OR EXISTS (SELECT 1 FROM {T} t WHERE t.CUSTOMER_ID=c.CUSTOMER_ID AND COALESCE(t.IS_FRAUD,FALSE)) GROUP BY 1 ORDER BY 1"),
        extract=lambda r: {x["customer_segment"]: x["elevated_risk_customers"] for x in r}, tol=0)
    # Q6 ---------------------------------------------------------------
    add(id="Q6", title=f"Customer lookup: {f1} {l1} (unique name)",
        text=f"For the customer named {f1} {l1}: how many completed transactions do they have, what is their total completed spend, and what was their largest completed transaction?",
        fmt='{"count": <int>, "total": <usd>, "max": <usd>}',
        gt_sql=(f"SELECT COUNT(*) AS COMPLETED_TXN_COUNT, SUM(t.AMOUNT) AS NET_REVENUE, MAX(t.AMOUNT) AS MAX_COMPLETED_TXN FROM {T} t "
                f"JOIN {C} c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE {OK} AND c.FIRST_NAME='{f1}' AND c.LAST_NAME='{l1}'"),
        extract=lambda r: {"count": r[0]["completed_txn_count"], "total": r[0]["net_revenue"], "max": r[0]["max_completed_txn"]}, tol=0.01)
    # Q7 ---------------------------------------------------------------
    add(id="Q7", title=f"Customer lookup: {f2} {l2} (ambiguous name, PREMIUM)",
        text=f"What is the total completed spend of {f2} {l2}, the PREMIUM-segment customer?",
        fmt='{"total": <usd>}',
        gt_sql=(f"SELECT SUM(t.AMOUNT) AS NET_REVENUE FROM {T} t JOIN {C} c ON c.CUSTOMER_ID=t.CUSTOMER_ID "
                f"WHERE {OK} AND c.FIRST_NAME='{f2}' AND c.LAST_NAME='{l2}' AND UPPER(TRIM(c.CUSTOMER_SEGMENT))='PREMIUM'"),
        extract=lambda r: {"total": r[0]["net_revenue"]}, tol=0.01)
    # Q8 ---------------------------------------------------------------
    add(id="Q8", title=f"Top 5 {seg} customers by completed spend",
        text=f"Who are the top 5 {seg} customers by total completed spend? Give the customer ID and spend.",
        fmt='[["<customer_id>", <spend_usd>], ... 5 entries, highest first]',
        gt_sql=(f"SELECT c.CUSTOMER_ID, SUM(t.AMOUNT) AS TOTAL_COMPLETED_SPEND FROM {T} t JOIN {C} c ON c.CUSTOMER_ID=t.CUSTOMER_ID "
                f"WHERE {OK} AND UPPER(TRIM(c.CUSTOMER_SEGMENT))='{seg}' GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 5"),
        extract=lambda r: [[x.get("customer_id") or x.get("customer_ref"), x["total_completed_spend"]] for x in r], tol=0.01)

    for q in qs:
        q["prompt"] = f"{q['text']}\nEnd your reply with a line: FINAL_ANSWER: {q['fmt']}"
    return qs


def a_discover(run, tables, status=True, distinct=(), preview=None):
    run.call("list_schemas", {})
    run.call("list_tables", {"schema_name": "BRONZE"})
    for t in tables:
        run.call("get_table_ddl", {"table_name": t})
    if preview:
        run.call("preview_table_rows", {"table_name": preview, "n": 3})
    for tbl, col in distinct:
        run.call("get_column_distinct_values", {"table_name": tbl, "column_name": col})


def a_sql(run, sql):
    run.sql.append(sql)
    return rows_of(run.call("execute_bronze_sql", {"sql": sql}))


def agent_a(qid, run, policy, P):
    """Scripted condition-A agent. Returns (rows, assumption_note)."""
    careful = policy == "careful"
    st = [("TRANSACTIONS_RAW", "STATUS")] if careful else []
    flt = f"WHERE {OK.replace('t.', 't.')}" if careful else ""
    flt_and = f"AND {OK}" if careful else ""
    note_status = "" if careful else "skipped status discovery; no status filter, so DECLINED/PENDING/REVERSED are counted"
    f1, l1 = P["unique_name"]
    f2, l2 = P["ambiguous_name"]
    TT, CC = "TRANSACTIONS_RAW", "CUSTOMERS_RAW"

    if qid == "Q1":
        a_discover(run, [TT, CC], distinct=st)
        return a_sql(run, f"SELECT c.CUSTOMER_SEGMENT, SUM(t.AMOUNT) AS NET_REVENUE FROM BRONZE.TRANSACTIONS_RAW t JOIN BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID {flt} GROUP BY 1 ORDER BY 1"), note_status
    if qid == "Q2":
        a_discover(run, [TT], distinct=st)
        s = "AND t.STATUS='COMPLETED'" if careful else ""
        sql = (f"WITH c AS (SELECT DISTINCT t.CUSTOMER_ID FROM BRONZE.TRANSACTIONS_RAW t WHERE t.TRANSACTION_TS>='{H1[0]}' AND t.TRANSACTION_TS<'2026-07-01' {s}), "
               f"r AS (SELECT DISTINCT t.CUSTOMER_ID FROM BRONZE.TRANSACTIONS_RAW t WHERE t.TRANSACTION_TS>='2026-07-01' AND t.TRANSACTION_TS<'2027-01-01' {s}) "
               "SELECT COUNT(*) AS COHORT_CUSTOMERS, COUNT_IF(r.CUSTOMER_ID IS NOT NULL) AS RETAINED_CUSTOMERS FROM c LEFT JOIN r ON c.CUSTOMER_ID=r.CUSTOMER_ID")
        return a_sql(run, sql), note_status
    if qid == "Q3":
        a_discover(run, [TT], distinct=st)
        return a_sql(run, f"SELECT t.CHANNEL, MEDIAN(t.AMOUNT) AS MEDIAN_TICKET FROM BRONZE.TRANSACTIONS_RAW t {flt} GROUP BY 1 ORDER BY 1"), note_status
    if qid == "Q4":
        a_discover(run, [TT, CC], distinct=st, preview=CC)
        sql = (f"SELECT ROUND(SUM(IFF(t.COUNTRY<>c.COUNTRY, t.AMOUNT, 0))/SUM(t.AMOUNT), 4) AS CROSS_BORDER_REVENUE_SHARE FROM BRONZE.TRANSACTIONS_RAW t "
               f"JOIN BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID {flt}")
        return a_sql(run, sql), note_status
    if qid == "Q5":
        a_discover(run, [CC], distinct=[(CC, "RISK_RATING")])
        sql = "SELECT CUSTOMER_SEGMENT, COUNT(*) AS ELEVATED_RISK_CUSTOMERS FROM BRONZE.CUSTOMERS_RAW WHERE RISK_RATING='HIGH' GROUP BY 1 ORDER BY 1"
        return a_sql(run, sql), "approximated 'elevated risk' as RISK_RATING='HIGH'; the rule 'or any fraud-flagged transaction' exists only in the dbt model"
    if qid in ("Q6", "Q7"):
        first, last = (f1, l1) if qid == "Q6" else (f2, l2)
        a_discover(run, [TT], distinct=st)
        found = run.call("find_customer_uuid_by_name", {"first_name": first, "last_name": last})
        matches = found.get("matches", [])
        if not matches:
            return None, "no customer found"
        note = ""
        if qid == "Q7" and careful:
            pick = next(m for m in matches if m["CUSTOMER_SEGMENT"] == "PREMIUM")
        else:
            pick = matches[0]
            if qid == "Q7":
                note = f"{len(matches)} customers share the name; took the first match and ignored the PREMIUM qualifier"
        cols = "COUNT(*) AS COMPLETED_TXN_COUNT, SUM(t.AMOUNT) AS NET_REVENUE, MAX(t.AMOUNT) AS MAX_COMPLETED_TXN"
        sql = f"SELECT {cols} FROM BRONZE.TRANSACTIONS_RAW t WHERE t.CUSTOMER_ID='{pick['CUSTOMER_ID']}' AND t.STATUS='COMPLETED'"
        return a_sql(run, sql), note
    if qid == "Q8":
        a_discover(run, [TT, CC], distinct=st + [(CC, "CUSTOMER_SEGMENT")])
        sql = (f"SELECT c.CUSTOMER_ID, c.FIRST_NAME, c.LAST_NAME, SUM(t.AMOUNT) AS TOTAL_COMPLETED_SPEND FROM BRONZE.TRANSACTIONS_RAW t "
               f"JOIN BRONZE.CUSTOMERS_RAW c ON c.CUSTOMER_ID=t.CUSTOMER_ID WHERE c.CUSTOMER_SEGMENT='AFFLUENT' {flt_and} "
               "GROUP BY 1,2,3 ORDER BY 4 DESC, 1 LIMIT 5")
        return a_sql(run, sql), note_status
    raise KeyError(qid)


def agent_b(qid, run, P, gold: GoldInterface):
    """Scripted condition-B agent. Returns (rows, note)."""
    def q(**kw):
        out = run.call("query_fintech_gold_mart", kw)
        if "error" not in out and out.get("rows") is not None:
            run.sql.append(getattr(gold, "last_sql", ""))
        return out

    run.call("get_fintech_semantic_catalog", {})
    f1, l1 = P["unique_name"]
    f2, l2 = P["ambiguous_name"]
    if qid == "Q1":
        return rows_of(q(metrics=["net_revenue"], group_by=["customer_segment"])), ""
    if qid == "Q2":
        return rows_of(q(retention={"cohort_from": H1[0], "cohort_to": H1[1], "retained_from": H2[0], "retained_to": H2[1]})), ""
    if qid == "Q3":
        return None, "catalog has no median metric (only mean/max); agent declined rather than guess"
    if qid == "Q4":
        return rows_of(q(metrics=["cross_border_revenue_share"])), ""
    if qid == "Q5":
        return rows_of(q(metrics=["elevated_risk_customers"], group_by=["customer_segment"])), ""
    if qid == "Q6":
        return rows_of(q(metrics=["completed_txn_count", "net_revenue", "max_completed_txn"], customer={"first_name": f1, "last_name": l1})), ""
    if qid == "Q7":
        first = q(metrics=["net_revenue"], customer={"first_name": f2, "last_name": l2})
        if first.get("status") == "ambiguous":
            return rows_of(q(metrics=["net_revenue"], customer={"first_name": f2, "last_name": l2, "customer_segment": "PREMIUM"})), ""
        return rows_of(first), ""
    if qid == "Q8":
        return rows_of(q(metrics=["total_completed_spend"], group_by=["customer"], filters={"customer_segment": "AFFLUENT"},
                         order_by="total_completed_spend", limit=5)), ""
    raise KeyError(qid)


# --------------------------------------------------------------------------
# LLM mode
# --------------------------------------------------------------------------
def anthropic_post(payload, key):
    req = urllib.request.Request(
        "https://api.anthropic.com/v1/messages", data=json.dumps(payload).encode(),
        headers={"x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return json.load(r)


def llm_agent(run: Run, model: str, key: str, post=anthropic_post, max_turns=15):
    messages = [{"role": "user", "content": run.prompt}]
    run.api_in = run.api_out = 0
    final = ""
    for _ in range(max_turns):
        resp = post({"model": model, "max_tokens": 2048, "system": SYSTEM_PROMPT, "tools": run.schemas, "messages": messages}, key)
        run.api_in += resp["usage"]["input_tokens"]
        run.api_out += resp["usage"]["output_tokens"]
        messages.append({"role": "assistant", "content": resp["content"]})
        uses = [b for b in resp["content"] if b["type"] == "tool_use"]
        final = "".join(b.get("text", "") for b in resp["content"] if b["type"] == "text")
        if not uses:
            break
        results = []
        for u in uses:
            out = run.call(u["name"], u["input"])
            if u["name"] == "execute_bronze_sql":
                run.sql.append(u["input"].get("sql", ""))
            results.append({"type": "tool_result", "tool_use_id": u["id"], "content": dumps(out)})
        messages.append({"role": "user", "content": results})
    m = re.search(r"FINAL_ANSWER:\s*(.+)", final, re.S)
    try:
        return json.loads(m.group(1).strip()) if m else None, final
    except json.JSONDecodeError:
        return None, final


# --------------------------------------------------------------------------
# Scoring
# --------------------------------------------------------------------------
def normkeys(x):
    if isinstance(x, dict):
        return {str(k).upper(): normkeys(v) for k, v in x.items()}
    if isinstance(x, list):
        return [normkeys(v) for v in x]
    return x


def approx(a, b, tol):
    if isinstance(a, dict):
        return isinstance(b, dict) and a.keys() == b.keys() and all(approx(a[k], b[k], tol) for k in a)
    if isinstance(a, list):
        return isinstance(b, list) and len(a) == len(b) and all(approx(x, y, tol) for x, y in zip(a, b))
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return abs(float(a) - float(b)) <= tol
    return a == b


def describe_diff(gt, ans):
    gt, ans = normkeys(gt), normkeys(ans)
    if ans is None:
        return "no answer produced"
    if isinstance(gt, dict) and isinstance(ans, dict):
        parts = []
        for k in gt:
            if k not in ans:
                parts.append(f"{k} missing")
            elif isinstance(gt[k], (int, float)) and isinstance(ans[k], (int, float)) and abs(gt[k] - ans[k]) > 1e-9:
                parts.append(f"{k}: expected {gt[k]:,.4f} got {ans[k]:,.4f} ({(ans[k] - gt[k]) / gt[k] * 100:+.1f}%)".replace(".0000", "") if gt[k] else f"{k}: expected 0 got {ans[k]}")
        return "; ".join(parts[:4]) or "keys differ"
    if isinstance(gt, list):
        return f"expected {[x[0] for x in gt]}, got {[x[0] if isinstance(x, list) else x for x in ans] if isinstance(ans, list) else ans}"
    return f"expected {gt}, got {ans}"


# --------------------------------------------------------------------------
# Orchestration and report
# --------------------------------------------------------------------------
def pick_params(sf: SF):
    _, r1 = sf.records(
        f"WITH n AS (SELECT FIRST_NAME, LAST_NAME FROM {DB}.BRONZE.CUSTOMERS_RAW GROUP BY 1,2 HAVING COUNT(*)=1) "
        f"SELECT d.FIRST_NAME, d.LAST_NAME FROM {DIM} d JOIN n ON n.FIRST_NAME=d.FIRST_NAME AND n.LAST_NAME=d.LAST_NAME "
        "WHERE d.TRANSACTION_COUNT>=8 ORDER BY d.CUSTOMER_ID LIMIT 1")
    _, r2 = sf.records(
        f"SELECT FIRST_NAME, LAST_NAME FROM {DIM} GROUP BY 1,2 HAVING COUNT(*)>=3 AND COUNT_IF(CUSTOMER_SEGMENT='PREMIUM')=1 "
        "ORDER BY MAX(IFF(CUSTOMER_SEGMENT='PREMIUM',TRANSACTION_COUNT,0)) DESC, 1, 2 LIMIT 1")
    return {"unique_name": (r1[0]["FIRST_NAME"], r1[0]["LAST_NAME"]), "ambiguous_name": (r2[0]["FIRST_NAME"], r2[0]["LAST_NAME"])}


def env_details(sf: SF, mode, model):
    counts = {}
    for name, tbl in [("BRONZE.CUSTOMERS_RAW", "BRONZE.CUSTOMERS_RAW"), ("BRONZE.TRANSACTIONS_RAW", "BRONZE.TRANSACTIONS_RAW"),
                      ("GOLD.DIM_CUSTOMERS", "GOLD.DIM_CUSTOMERS"), ("GOLD.FCT_TRANSACTIONS", "GOLD.FCT_TRANSACTIONS")]:
        counts[name] = sf.query(f"SELECT COUNT(*) FROM {DB}.{tbl}")[1][0][0]
    try:
        _, rows = sf.records(f"SHOW WAREHOUSES LIKE '{sf.warehouse}'")
        size = rows[0]["size"] if rows else "unknown"
    except Exception:
        size = "unknown"
    return {
        "counts": counts, "warehouse": f"{sf.warehouse} ({size})", "mode": mode, "model": model,
        "python": platform.python_version(), "connector": snowflake.connector.__version__,
        "date": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d %H:%M UTC"),
    }


def pctl(vals, p):
    s = sorted(vals)
    return s[min(len(s) - 1, int(round(p * (len(s) - 1))))]


def run_benchmark(args):
    load_env(ROOT / ".env")
    key = os.environ.get("ANTHROPIC_API_KEY")
    mode = args.mode if args.mode != "auto" else ("llm" if key else "sim")
    if mode == "llm" and not key:
        sys.exit("ANTHROPIC_API_KEY is not set; use --mode sim.")
    sf = SF(args.role, args.warehouse)
    env = env_details(sf, mode, args.model if mode == "llm" else "none (deterministic tool-call scripts)")
    P = pick_params(sf)
    qs = q_defs(P)
    if args.only:
        qs = [q for q in qs if q["id"] in args.only.split(",")]
    gold = GoldInterface(sf)
    gold.build_catalog()
    tools_a, tools_b = build_tools_a(sf), {"get_fintech_semantic_catalog": gold.get_fintech_semantic_catalog,
                                          "query_fintech_gold_mart": gold.query_fintech_gold_mart}
    conditions = ([("A-careful", "A", "careful"), ("A-naive", "A", "naive"), ("B", "B", None)] if mode == "sim"
                  else [("A", "A", None), ("B", "B", None)])
    # warm the warehouse so resume time does not pollute the first measurement
    sf.query(f"SELECT COUNT(*) FROM {T}")
    print(f"mode={mode} warehouse={env['warehouse']} questions={[q['id'] for q in qs]} repeats={args.repeats}")

    results = {}
    for q in qs:
        # 1. ground truth first
        start = len(sf.log)
        _, rows = sf.records(q["gt_sql"])
        gt_ms = sum(ms for _, ms in sf.log[start:])
        gt = q["extract"]([{k.lower(): v for k, v in r.items()} for r in rows])
        entry = {"q": q, "gt": gt, "gt_ms": gt_ms, "conds": {}}
        for label, side, policy in conditions:
            reps = []
            for _ in range(args.repeats):
                tools, schemas = (tools_a, TOOL_SCHEMAS_A) if side == "A" else (tools_b, TOOL_SCHEMAS_B)
                run = Run(sf, label, q["prompt"], tools, schemas)
                final_text, note, answer = "", "", None
                if mode == "sim":
                    out = agent_a(q["id"], run, policy, P) if side == "A" else agent_b(q["id"], run, P, gold)
                    rws, note = out
                    answer = q["extract"](rws) if rws else None
                    final_text = "FINAL_ANSWER: " + dumps(answer)
                else:
                    answer, final_text = llm_agent(run, args.model, key)
                m = run.finish(final_text)
                m["answer"], m["note"], m["sql"] = answer, note, list(run.sql)
                m["calls_detail"] = run.calls
                reps.append(m)
            entry["conds"][label] = reps
        results[q["id"]] = entry
        print(f"  {q['id']} done")

    # server-side elapsed times
    all_q = [qid for e in results.values() for reps in e["conds"].values() for m in reps for qid in m["qids"]]
    server = sf.server_times(all_q)
    for e in results.values():
        for reps in e["conds"].values():
            for m in reps:
                ts = [server[x] for x in m["qids"] if x in server]
                m["sf_server_ms"] = sum(ts) if len(ts) == len(m["qids"]) and ts else None
    return env, P, results, conditions


def summarize(results, label):
    per_q = []
    for qid, e in results.items():
        reps = e["conds"][label]
        last = reps[-1]
        ok = last["answer"] is not None and approx(normkeys(e["gt"]), normkeys(last["answer"]), e["q"]["tol"])
        srv = [m["sf_server_ms"] for m in reps if m["sf_server_ms"] is not None]
        per_q.append({
            "qid": qid, "ok": ok, "calls": last["calls"], "in": last["input_tokens"], "out": last["output_tokens"],
            "res_tok": last["result_tokens"], "res_kb": last["result_kb"], "base": last["base_tokens"],
            "wall": statistics.median(m["wall_ms"] for m in reps), "sfc": statistics.median(m["sf_client_ms"] for m in reps),
            "sfs": statistics.median(srv) if srv else None, "last": last,
            "diff": "" if ok else (describe_diff(e["gt"], last["answer"]) + (f" | cause: {last['note']}" if last["note"] else "")),
        })
    return per_q


def fmt_ms(v):
    return "n/a" if v is None else f"{v:,.0f}"


def write_report(env, P, results, conditions, repeats):
    labels = [c[0] for c in conditions]
    summ = {l: summarize(results, l) for l in labels}
    L = []
    L += ["# MCP tool granularity benchmark", "",
          f"Generated {env['date']} by `scripts/benchmark_mcp_interfaces.py`.", "", "## Environment", "",
          f"- Database: `{DB}`; warehouse: **{env['warehouse']}**, role `RL_DATA_ENGINEER` (result cache disabled)",
          "- Row counts: " + ", ".join(f"`{k}` = {v:,}" for k, v in env["counts"].items()),
          f"- Mode: **{env['mode']}**; model/harness: {env['model']}",
          "- Token counting: " + ("exact counts from the Anthropic API" if env["mode"] == "llm" else "`tiktoken` cl100k_base, an OpenAI tokenizer used as a proxy; Claude's tokenizer differs, so treat absolute numbers as approximate and ratios as indicative"),
          f"- Repeats per (question, condition): {repeats}; latency is the median over repeats, tokens are deterministic",
          f"- Customers used: unique name **{' '.join(P['unique_name'])}**, ambiguous name **{' '.join(P['ambiguous_name'])}**",
          f"- Python {env['python']}, snowflake-connector-python {env['connector']}", ""]
    if env["mode"] == "sim":
        L += ["> **What this does and does not measure.** No LLM took part. Each condition is a scripted agent whose tool calls really executed on Snowflake. "
              "Call counts, payload sizes, context growth and Snowflake time are therefore real properties of the two interfaces. "
              "Accuracy in condition A is **not** a measurement of model ability: it reflects the assumptions written into two scripted policies "
              "(`careful`: inspects statuses and handles ambiguity but cannot know dbt-only rules; `naive`: skips status discovery and ignores ambiguity). "
              "Condition B's accuracy is largely by construction, because the semantic layer encodes the business rules. "
              "Latency is tool-side only (no model inference time). Failure modes that need a real model, such as mis-copied IDs, cannot occur here. "
              "Set `ANTHROPIC_API_KEY` to run the same questions through a real tool-use loop.", ""]

    L += ["## Summary", "", "| Condition | Mean tool calls | Mean input tokens / question | Total input tokens (all questions) | Mean tool-result tokens | Mean result KB | p50 latency ms | Max latency ms | Mean Snowflake ms (server) | Accuracy |",
          "|---|---|---|---|---|---|---|---|---|---|"]
    for l in labels:
        s = summ[l]
        srv = [x["sfs"] for x in s if x["sfs"] is not None]
        walls = [x["wall"] for x in s]
        L.append(f"| {l} | {statistics.mean(x['calls'] for x in s):.1f} | {statistics.mean(x['in'] for x in s):,.0f} | {sum(x['in'] for x in s):,} | "
                 f"{statistics.mean(x['res_tok'] for x in s):,.0f} | {statistics.mean(x['res_kb'] for x in s):.1f} | {pctl(walls, .5):,.0f} | {max(walls):,.0f} | "
                 f"{fmt_ms(statistics.mean(srv)) if srv else 'n/a'} | {sum(x['ok'] for x in s)}/{len(s)} |")
    L += ["", "Input tokens are cumulative across the conversation: every model turn re-reads the system prompt, the tool definitions and all earlier calls and results.", ""]
    base = {l: summ[l][0]["base"] for l in labels}
    L += ["Fixed per-turn context before any tool result (system prompt + tool definitions + question): "
          + ", ".join(f"{l} ≈ {summ[l][0]['base']:,} tokens" for l in labels) + ".", ""]

    L += ["## Per-question breakdown", ""]
    for qid, e in results.items():
        q = e["q"]
        L += [f"### {qid}. {q['title']}", "", f"**Question:** {q['text']}", "", f"**Ground truth:** `{dumps(e['gt'])}` (reference SQL ran in {e['gt_ms']:,.0f} ms)", "",
              "```sql", q["gt_sql"], "```", "",
              "| Condition | Calls | Input tokens | Result tokens | Result KB | Wall ms | Snowflake ms (client / server) | Correct | Failure mode |", "|---|---|---|---|---|---|---|---|---|"]
        for l in labels:
            x = next(s for s in summ[l] if s["qid"] == qid)
            L.append(f"| {l} | {x['calls']} | {x['in']:,} | {x['res_tok']:,} | {x['res_kb']:.1f} | {x['wall']:,.0f} | {x['sfc']:,.0f} / {fmt_ms(x['sfs'])} | "
                     f"{'yes' if x['ok'] else '**NO**'} | {x['diff'] or '-'} |")
        L.append("")
        for l in labels:
            x = next(s for s in summ[l] if s["qid"] == qid)
            L.append(f"- **{l}** tool sequence: `{' → '.join(x['last']['sequence'])}`; agent answer: `{dumps(x['last']['answer'])}`")
            for s in x["last"]["sql"]:
                L += ["", "  ```sql", "  " + s.replace("\n", "\n  "), "  ```"]
        L.append("")

    # findings
    L += ["## Findings", ""]
    for l in labels:
        x = max(summ[l], key=lambda z: z["in"])
        big = x["last"]["biggest"]
        L.append(f"- **{l}** worst token bloat: {x['qid']} with {x['in']:,} cumulative input tokens over {x['calls']} calls"
                 + (f"; largest single result was `{big['tool']}` at {big['result_tokens']:,} tokens ({big['result_bytes'] / 1024:.1f} KB)." if big else "."))
    wrong = [(l, x) for l in labels for x in summ[l] if not x["ok"]]
    L += ["", "Wrong or missing answers:", ""]
    L += [f"- **{l} / {x['qid']}**: {x['diff']}" for l, x in wrong] or ["- none"]
    a_labels = [l for l in labels if l.startswith("A")]
    b_total = sum(x["in"] for x in summ["B"])
    for l in a_labels:
        L.append("")
        L.append(f"- {l} used {sum(x['in'] for x in summ[l]) / b_total:.1f}x the input tokens of B across the eight questions "
                 f"and {statistics.mean(x['calls'] for x in summ[l]) / statistics.mean(x['calls'] for x in summ['B']):.1f}x the tool calls.")
    L += ["", "Caveats:", "",
          "- Condition B's interface was written for these questions and covers 7 of 8; Q3 shows the cost of consolidation: a metric that is not in the catalog cannot be answered at all, while condition A can write any SQL.",
          "- `preview_table_rows` in condition A returns clear-text PII (email, national ID, card data) to the model. Condition B never exposes those columns.",
          "- Customer IDs in this dataset are short strings (`CUST-0000000`), not UUIDs, so truncation of long IDs is less likely here than the scenario assumes.",
          "- Condition B's semantic catalog is built once at server start and cached, as a real MCP server would; its few warm-up queries are not in the per-question latency.",
          "- Snowflake times are small relative to model latency in a real deployment; compare tool-call counts and tokens first.", ""]
    RESULTS_MD.write_text("\n".join(L))
    return "\n".join(L)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--mode", choices=["auto", "sim", "llm"], default="auto")
    ap.add_argument("--model", default="claude-sonnet-4-6")
    ap.add_argument("--repeats", type=int, default=3)
    ap.add_argument("--only", help="comma-separated question ids, e.g. Q1,Q6")
    ap.add_argument("--role", default="RL_DATA_ENGINEER")
    ap.add_argument("--warehouse", default="WH_DBT_M")
    args = ap.parse_args()
    env, P, results, conditions = run_benchmark(args)
    print(write_report(env, P, results, conditions, args.repeats))
    print(f"\nSaved {RESULTS_MD.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
