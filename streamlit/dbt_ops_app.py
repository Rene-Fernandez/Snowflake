"""
dbt Ops: Pipeline Board. Streamlit in Snowflake app, FINTECH_PROD.GOLD, warehouse runtime.

A read-only board for people who want to SEE the dbt pipeline instead of running commands:
last run, durations, models, tests, the task graph and the lineage DAG. It reads Snowflake's own
metadata and never runs, resumes or changes anything.

Where the data comes from
  * dbt executions   INFORMATION_SCHEMA.DBT_PROJECT_EXECUTION_HISTORY()
  * model and test   SYSTEM$GET_DBT_LOG(query_id), parsed. The log is the only per-model and per-test
    results         record there is: nothing is stored, so history is whatever Snowflake still keeps.
  * task graph       INFORMATION_SCHEMA.TASK_DEPENDENTS() and TASK_HISTORY()
  * DAG              SNOWFLAKE.CORE.GET_LINEAGE() on the four GOLD tables
  * freshness        INFORMATION_SCHEMA.TABLES (last_altered, row_count)

Access model (same as the fraud app): the app runs with its OWNER's rights, role RL_STREAMLIT_APP,
not the viewer's. Lineage respects that role's privileges: BRONZE sources show up as '***.***'
because the owner role cannot see them, and the board draws them as one hidden node.
"""
import json
import re

import pandas as pd
import streamlit as st
from snowflake.snowpark.context import get_active_session

DB = "FINTECH_PROD"
OPS = f"{DB}.OPS"
RUN_TASK = f"{OPS}.TASK_DBT_RUN"
GOLD_TABLES = ["DIM_CUSTOMERS", "FCT_TRANSACTIONS", "AGG_CUSTOMER_RISK_SUMMARY", "AGG_DAILY_CATEGORY_SPEND"]
MODELS = [
    ("SILVER", "STG_CUSTOMERS"), ("SILVER", "STG_TRANSACTIONS"),
    ("GOLD", "DIM_CUSTOMERS"), ("GOLD", "FCT_TRANSACTIONS"),
    ("GOLD", "AGG_CUSTOMER_RISK_SUMMARY"), ("GOLD", "AGG_DAILY_CATEGORY_SPEND"),
]
HIDDEN = "***.***"   # what lineage returns for objects the owner role cannot see
UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
ANSI = re.compile(r"\x1b\[[0-9;]*m")
MODEL_LINE = re.compile(r"\d+ of \d+ (OK|ERROR|WARN|SKIP)\b.*?\bmodel (\S+)\s+\.+\s+\[(\w+)(?: \d+)?(?: in ([\d.]+)s)?\]")
TEST_LINE = re.compile(r"\d+ of \d+ (PASS|FAIL|WARN|ERROR)\s+(\S+)\s+\.*\s*\[(\w+)(?: \d+)?(?: in ([\d.]+)s)?\]")
COLORS = {"SUCCESS": "#c9ecd3", "ERROR": "#f6c7c3", "UNKNOWN": "#e4e6ea"}

st.set_page_config(page_title="dbt Ops: Pipeline Board", layout="wide")


# --------------------------------------------------------------------------
# Data access. Every loader returns (value, error_text) so one missing privilege
# shows a message on its own panel instead of breaking the page.
# --------------------------------------------------------------------------
def run(sql: str) -> pd.DataFrame:
    return get_active_session().sql(sql).to_pandas()


def safe(fn, *args):
    try:
        return fn(*args), None
    except Exception as exc:  # noqa: BLE001 - show the real Snowflake error to the operator
        return None, str(exc).splitlines()[0][:300]


@st.cache_data(ttl=120, show_spinner=False)
def load_executions() -> pd.DataFrame:
    df = run(f"""
        SELECT query_id, query_start_time, query_end_time, command, args, state, warehouse,
               dbt_version, error_message
        FROM TABLE({DB}.INFORMATION_SCHEMA.DBT_PROJECT_EXECUTION_HISTORY())
        ORDER BY query_start_time DESC LIMIT 50""")
    df["SECONDS"] = (pd.to_datetime(df["QUERY_END_TIME"]) - pd.to_datetime(df["QUERY_START_TIME"])).dt.total_seconds().round(1)
    return df


@st.cache_data(ttl=300, show_spinner=False)
def load_log(query_id: str) -> str:
    if not UUID.match(query_id):
        raise ValueError("not a query id")
    return str(get_active_session().sql(f"SELECT SYSTEM$GET_DBT_LOG('{query_id}')").collect()[0][0])


def parse_log(text: str):
    """Returns (models, tests) DataFrames from the dbt log of one execution."""
    models, tests = [], []
    for raw in ANSI.sub("", text).splitlines():
        if "[info" not in raw:
            continue
        m = MODEL_LINE.search(raw)
        if m:
            models.append({"MODEL": m.group(2).upper(), "RESULT": m.group(1), "STATUS": m.group(3).upper(),
                           "SECONDS": float(m.group(4)) if m.group(4) else None})
            continue
        t = TEST_LINE.search(raw)
        if t:
            tests.append({"TEST": t.group(2), "RESULT": t.group(1), "SECONDS": float(t.group(4)) if t.group(4) else None})
    return pd.DataFrame(models, columns=["MODEL", "RESULT", "STATUS", "SECONDS"]), pd.DataFrame(tests, columns=["TEST", "RESULT", "SECONDS"])


@st.cache_data(ttl=300, show_spinner=False)
def load_freshness() -> pd.DataFrame:
    pairs = " OR ".join(f"(table_schema = '{s}' AND table_name = '{t}')" for s, t in MODELS)
    return run(f"""
        SELECT table_schema || '.' || table_name AS MODEL, table_type AS TYPE, row_count AS ROW_COUNT, last_altered AS LAST_BUILT
        FROM {DB}.INFORMATION_SCHEMA.TABLES WHERE {pairs} ORDER BY table_schema, table_name""")


@st.cache_data(ttl=300, show_spinner=False)
def load_edges() -> pd.DataFrame:
    frames = []
    for t in GOLD_TABLES:
        frames.append(run(f"""
            SELECT source_object_schema || '.' || source_object_name AS SRC, source_object_domain AS SRC_TYPE,
                   target_object_schema || '.' || target_object_name AS DST
            FROM TABLE(SNOWFLAKE.CORE.GET_LINEAGE('{DB}.GOLD.{t}', 'TABLE', 'UPSTREAM', 3))"""))
    return pd.concat(frames).drop_duplicates().reset_index(drop=True)


@st.cache_data(ttl=120, show_spinner=False)
def load_task_graph() -> pd.DataFrame:
    df = run(f"""
        SELECT name AS TASK, predecessors AS AFTER_TASK, state AS STATE, schedule AS SCHEDULE
        FROM TABLE({DB}.INFORMATION_SCHEMA.TASK_DEPENDENTS(TASK_NAME => '{RUN_TASK}', RECURSIVE => TRUE))""")
    df["AFTER_TASK"] = df["AFTER_TASK"].apply(lambda v: ", ".join(t.split(".")[-1] for t in json.loads(v)) if v else "")
    return df


@st.cache_data(ttl=120, show_spinner=False)
def load_task_history() -> pd.DataFrame:
    return run(f"""
        SELECT name AS TASK, state AS STATE, scheduled_time AS SCHEDULED, completed_time AS COMPLETED,
               DATEDIFF('second', query_start_time, completed_time) AS SECONDS, error_message AS ERROR
        FROM TABLE({DB}.INFORMATION_SCHEMA.TASK_HISTORY(RESULT_LIMIT => 50))
        WHERE name LIKE 'TASK_DBT%' ORDER BY scheduled_time DESC LIMIT 15""")


# --------------------------------------------------------------------------
# Presentation helpers
# --------------------------------------------------------------------------
def build_dot(edges: pd.DataFrame, models: pd.DataFrame) -> str:
    """Graphviz DOT: left to right, nodes coloured by the latest run, labelled with build seconds."""
    status = {}
    if models is not None and len(models):
        for _, r in models.iterrows():
            status[r["MODEL"]] = (r["STATUS"], r["SECONDS"])

    def node_id(name: str) -> str:
        return "hidden_sources" if name == HIDDEN else name

    nodes = {}
    for _, e in edges.iterrows():
        for name in (e["SRC"], e["DST"]):
            nodes[node_id(name)] = name
    lines = ["digraph G {", "rankdir=LR;", 'node [shape=box, style="rounded,filled", fontname="Helvetica", fontsize=11];',
             'edge [color="#6b7280"];']
    for nid, name in sorted(nodes.items()):
        if nid == "hidden_sources":
            lines.append('hidden_sources [label="BRONZE sources\\n(hidden from this role)", fillcolor="#f3f4f6", style="rounded,dashed,filled"];')
            continue
        st_, secs = status.get(name, ("UNKNOWN", None))
        color = COLORS["SUCCESS"] if st_ == "SUCCESS" else COLORS["ERROR"] if st_ == "ERROR" else COLORS["UNKNOWN"]
        label = name.replace(".", "\\n") + (f"\\n{secs:.1f}s" if secs is not None else "")
        lines.append(f'"{nid}" [label="{label}", fillcolor="{color}"];')
    seen = set()
    for _, e in edges.iterrows():
        pair = (node_id(e["SRC"]), node_id(e["DST"]))
        if pair not in seen:
            seen.add(pair)
            lines.append(f'"{pair[0]}" -> "{pair[1]}";')
    lines.append("}")
    return "\n".join(lines)


def latest(df: pd.DataFrame, command: str):
    rows = df[df["COMMAND"].str.lower() == command]
    return rows.iloc[0] if len(rows) else None


def panel_error(err: str, what: str):
    st.warning(f"{what} is not available: {err}")


# --------------------------------------------------------------------------
# Page
# --------------------------------------------------------------------------
st.title("dbt Ops: Pipeline Board")
st.caption("Read-only view of the dbt project running inside Snowflake. Runs with its owner's rights as RL_STREAMLIT_APP, "
           "so every viewer sees the same data. Nothing here runs or changes the pipeline.")

with st.sidebar:
    st.subheader("Board")
    if st.button("Refresh now"):
        st.cache_data.clear()
        st.rerun()
    st.caption("Data is cached for 2 to 5 minutes.")

executions, err_exec = safe(load_executions)
run_row = latest(executions, "run") if executions is not None else None
test_row = latest(executions, "test") if executions is not None else None

run_models = pd.DataFrame(columns=["MODEL", "RESULT", "STATUS", "SECONDS"])
test_results = pd.DataFrame(columns=["TEST", "RESULT", "SECONDS"])
err_log = None
if run_row is not None:
    log, err_log = safe(load_log, run_row["QUERY_ID"])
    if log:
        run_models, _ = parse_log(log)
if test_row is not None:
    log, e2 = safe(load_log, test_row["QUERY_ID"])
    err_log = err_log or e2
    if log:
        _, test_results = parse_log(log)

# ---- KPI cards ----------------------------------------------------------
fresh, err_fresh = safe(load_freshness)
k1, k2, k3, k4, k5 = st.columns(5)
if err_exec:
    panel_error(err_exec, "dbt execution history")
elif run_row is None:
    k1.metric("Last dbt run", "none yet")
else:
    k1.metric("Last dbt run", str(run_row["STATE"]), str(run_row["QUERY_START_TIME"])[:16])
    k2.metric("Run duration", f"{run_row['SECONDS']:.0f} s")
if len(run_models):
    ok = int((run_models["STATUS"] == "SUCCESS").sum())
    k3.metric("Models built", f"{ok} of {len(run_models)}")
if len(test_results):
    passed = int((test_results["RESULT"] == "PASS").sum())
    k4.metric("Tests passed (last test run)", f"{passed} of {len(test_results)}")
elif test_row is None and not err_exec:
    k4.metric("Tests passed", "no test run yet")
if fresh is not None and len(fresh):
    newest = pd.to_datetime(fresh["LAST_BUILT"]).max()
    k5.metric("Newest mart built", str(newest)[:16])
if err_log:
    panel_error(err_log, "The dbt log (per-model and per-test results)")

tab_dag, tab_runs, tab_models, tab_tests, tab_tasks = st.tabs(["DAG", "Runs", "Models", "Tests", "Task graph"])

with tab_dag:
    edges, err = safe(load_edges)
    if err:
        panel_error(err, "Lineage")
    elif edges is None or edges.empty:
        st.info("No lineage edges are visible to this role yet.")
    else:
        st.graphviz_chart(build_dot(edges, run_models), use_container_width=True)
        st.caption("Boxes are tables and views, coloured by the last dbt run (green built, red failed, grey not in the log). "
                   "Seconds are the build time of that model. Edges come from Snowflake lineage, not from the dbt manifest, "
                   "and only show objects this role may see.")

with tab_runs:
    if err_exec:
        panel_error(err_exec, "dbt execution history")
    elif executions is None or executions.empty:
        st.info("No dbt executions yet.")
    else:
        chart = executions.sort_values("QUERY_START_TIME").set_index("QUERY_START_TIME")[["SECONDS"]]
        st.bar_chart(chart)
        st.dataframe(executions[["QUERY_START_TIME", "COMMAND", "ARGS", "STATE", "SECONDS", "WAREHOUSE", "DBT_VERSION", "ERROR_MESSAGE"]],
                     use_container_width=True, hide_index=True)
        st.caption("History is what Snowflake still keeps; this board does not store runs. Trends over weeks need a table "
                   "that a task fills after each run (not built).")

with tab_models:
    if len(run_models):
        merged = run_models.rename(columns={"SECONDS": "BUILD_SECONDS"})
        if fresh is not None:
            merged = merged.merge(fresh, on="MODEL", how="left")
        st.dataframe(merged, use_container_width=True, hide_index=True)
    elif err_fresh:
        panel_error(err_fresh, "Model freshness")
    elif fresh is not None:
        st.dataframe(fresh, use_container_width=True, hide_index=True)
        st.caption("No run log is available, so only freshness is shown.")

with tab_tests:
    if len(test_results):
        counts = test_results["RESULT"].value_counts().rename_axis("RESULT").reset_index(name="TESTS")
        c1, c2 = st.columns([1, 3])
        c1.dataframe(counts, hide_index=True)
        only_bad = c2.checkbox("Show only tests that did not pass", value=False)
        view = test_results[test_results["RESULT"] != "PASS"] if only_bad else test_results
        c2.dataframe(view.sort_values("SECONDS", ascending=False), use_container_width=True, hide_index=True)
    else:
        st.info("No test run found in the execution history.")

with tab_tasks:
    graph, err = safe(load_task_graph)
    if err:
        panel_error(err, "The task graph")
    elif graph is not None:
        st.dataframe(graph, use_container_width=True, hide_index=True)
        st.caption("AFTER_TASK is the arrow of the graph. A suspended child is skipped when the root task is executed by hand.")
    hist, err = safe(load_task_history)
    if err:
        panel_error(err, "Task history")
    elif hist is not None:
        st.dataframe(hist, use_container_width=True, hide_index=True)
        if hist.empty:
            st.caption("Task history keeps 7 days; nothing ran in that window.")
