"""
dbt Ops: Pipeline Board. Streamlit in Snowflake app, FINTECH_PROD.GOLD, warehouse runtime.

A board for people who want to SEE the dbt pipeline instead of running commands: last run, durations,
models, tests, the task graph and the lineage DAG, with the source and the compiled SQL of every model.
It reads Snowflake's own metadata. The one thing it can change is to start the existing run task
(sidebar, behind a confirmation): it never edits, resumes or suspends anything.

Where the data comes from
  * dbt executions   INFORMATION_SCHEMA.DBT_PROJECT_EXECUTION_HISTORY()
  * model and test   SYSTEM$GET_DBT_LOG(query_id), parsed. The log is the only per-model and per-test
    results         record there is: nothing is stored, so history is whatever Snowflake still keeps.
  * task graph       INFORMATION_SCHEMA.TASK_DEPENDENTS() and TASK_HISTORY()
  * DAG              SNOWFLAKE.CORE.GET_LINEAGE() on the four GOLD tables
  * freshness        INFORMATION_SCHEMA.TABLES (last_altered, row_count)
  * model source     the Git repository stage, pinned to the commit the live dbt project was deployed from
                     (SHOW VERSIONS IN DBT PROJECT), read with a plain-text file format
  * compiled SQL     the "On model.x:" statements in the dbt run log: the SQL that really ran, with
                     ref() and source() already replaced by table names

Manual run: EXECUTE TASK on TASK_DBT_RUN. The task runs as its owner (RL_DATA_ENGINEER) on WH_DBT_M, so the
app role needs only OPERATE on that one task. Because the app runs with its owner's rights, EVERY viewer of
the app can start a run: that is why only RL_DATA_ENGINEER (and roles above it) may open the app.

Access model (same as the fraud app): the app runs with its OWNER's rights, role RL_STREAMLIT_APP,
not the viewer's. Lineage respects that role's privileges: BRONZE sources show up as '***.***'
because the owner role cannot see them, and the board draws them as one hidden node.
"""
import json
import re
import time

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
REPO = f"{OPS}.FINTECH_REPO"
TEXT_FORMAT = f"{OPS}.TEXT_FILE_FORMAT"   # CSV with no delimiters: returns a whole file as one value
SHA = re.compile(r"^[0-9a-f]{40}$")
STAGE_PATH = re.compile(r"^[\w./-]+$")
STATEMENT = re.compile(r'On (model\.[\w.]+): (?!Close\b|Open\b)(.*?)\n?/\* \{"app": "dbt".*?"node_id": "\1"\} \*/;', re.S)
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


def parse_statements(text: str) -> dict:
    """{MODEL_NAME: [sql, ...]}: the statements dbt actually sent for each model, from the run log."""
    out = {}
    for m in STATEMENT.finditer(ANSI.sub("", text)):
        out.setdefault(m.group(1).split(".")[-1].upper(), []).append(m.group(2).strip())
    return out


@st.cache_data(ttl=300, show_spinner=False)
def load_deployed_commit() -> str:
    """Git commit the live dbt project was deployed from."""
    for row in get_active_session().sql(f"SHOW VERSIONS IN DBT PROJECT {OPS}.FINTECH_DBT").collect():
        r = row.as_dict()
        if str(r.get("is_live")).lower() == "true":
            sha = str(r.get("git_commit_hash") or "")
            if SHA.match(sha):
                return sha
    raise ValueError("the live dbt project version has no git commit recorded")


@st.cache_data(ttl=600, show_spinner=False)
def load_model_paths(sha: str) -> dict:
    """{MODEL_NAME: stage path} for every .sql file under models/ at that commit."""
    if not SHA.match(sha):
        raise ValueError("bad commit id")
    paths = {}
    for row in get_active_session().sql(f"LIST @{REPO}/commits/{sha}/dbt_project/models/").collect():
        name = row.as_dict()["name"]
        if name.endswith(".sql"):
            paths[name.rsplit("/", 1)[-1][:-4].upper()] = "/".join(name.split("/")[1:])   # drop the leading 'fintech_repo'
    return paths


@st.cache_data(ttl=600, show_spinner=False)
def load_source(path: str) -> str:
    if not STAGE_PATH.match(path):
        raise ValueError("bad path")
    row = get_active_session().sql(f"SELECT $1 FROM @{REPO}/{path} (FILE_FORMAT => '{TEXT_FORMAT}')").collect()
    return str(row[0][0]) if row else ""


def latest_task_state() -> str:
    """State of the most recent TASK_DBT_RUN execution ('' if none in the history window)."""
    df = run(f"""
        SELECT state FROM TABLE({DB}.INFORMATION_SCHEMA.TASK_HISTORY(TASK_NAME => 'TASK_DBT_RUN', RESULT_LIMIT => 1))""")
    return str(df.iloc[0, 0]) if len(df) else ""


def trigger_run(viewer: str) -> str:
    """Start the existing run task and wait for it. Returns the final task state."""
    session = get_active_session()
    tag = re.sub(r"[^\w@.-]", "_", viewer)[:60] or "unknown"
    session.sql(f"ALTER SESSION SET QUERY_TAG = 'dbt_ops_board:{tag}'").collect()
    if latest_task_state() in ("SCHEDULED", "EXECUTING"):
        raise RuntimeError("TASK_DBT_RUN is already running")
    session.sql(f"EXECUTE TASK {RUN_TASK}").collect()
    time.sleep(3)
    for _ in range(40):                       # up to about 2 minutes
        state = latest_task_state()
        if state in ("SUCCEEDED", "FAILED", "CANCELLED"):
            return state
        time.sleep(3)
    return "STILL RUNNING"


# --------------------------------------------------------------------------
# Presentation helpers
# --------------------------------------------------------------------------
def build_dot(edges: pd.DataFrame, models: pd.DataFrame, focus: str = None, zoom: bool = False) -> str:
    """Graphviz DOT, left to right, nodes coloured by the latest run and labelled with build seconds.
    focus: highlight that model. zoom: draw only the focus model, its parents and its children."""
    status = {}
    if models is not None and len(models):
        for _, r in models.iterrows():
            status[r["MODEL"]] = (r["STATUS"], r["SECONDS"])
    if focus and zoom:
        keep = {focus} | set(edges.loc[edges["DST"] == focus, "SRC"]) | set(edges.loc[edges["SRC"] == focus, "DST"])
        edges = edges[edges["SRC"].isin(keep) & edges["DST"].isin(keep)]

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
        mark = ', penwidth=3, color="#1f4e79"' if name == focus else ""
        lines.append(f'"{nid}" [label="{label}", fillcolor="{color}"{mark}];')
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

    st.divider()
    st.subheader("Run the pipeline")
    viewer = (getattr(getattr(st, "user", None), "user_name", None)
              or getattr(getattr(st, "experimental_user", None), "user_name", None) or "unknown")
    st.caption(f"Starts TASK_DBT_RUN now: `dbt run --target prod`, which rebuilds the 6 models in SILVER and GOLD. "
               f"It runs as the task owner on WH_DBT_M. Anyone who can open this board can do it. You are: {viewer}.")
    sure = st.checkbox("I understand this rebuilds the marts now")
    if st.button("Run now", disabled=not sure, type="primary"):
        with st.status("Starting TASK_DBT_RUN...", expanded=True) as box:
            try:
                final = trigger_run(viewer)
                box.update(label=f"TASK_DBT_RUN finished: {final}", state="complete" if final == "SUCCEEDED" else "error")
                st.session_state["last_trigger"] = f"{final} (started from this board by {viewer})"
            except Exception as exc:  # noqa: BLE001
                box.update(label="Could not run", state="error")
                st.session_state["last_trigger"] = f"Not run: {str(exc).splitlines()[0][:200]}"
        st.cache_data.clear()
        st.rerun()
    if st.session_state.get("last_trigger"):
        st.info(st.session_state["last_trigger"])

executions, err_exec = safe(load_executions)
run_row = latest(executions, "run") if executions is not None else None
test_row = latest(executions, "test") if executions is not None else None

run_models = pd.DataFrame(columns=["MODEL", "RESULT", "STATUS", "SECONDS"])
test_results = pd.DataFrame(columns=["TEST", "RESULT", "SECONDS"])
err_log = None
run_log_text = ""
if run_row is not None:
    log, err_log = safe(load_log, run_row["QUERY_ID"])
    if log:
        run_log_text = log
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
        names = [f"{sch}.{tbl}" for sch, tbl in MODELS]
        if hasattr(st, "pills"):
            focus = st.pills("Click a model to zoom in", names, selection_mode="single")
        else:
            focus = st.selectbox("Pick a model to zoom in", ["(none)"] + names)
            focus = None if focus == "(none)" else focus
        st.graphviz_chart(build_dot(edges, run_models, focus=focus), use_container_width=True)
        st.caption("Boxes are tables and views, coloured by the last dbt run (green built, red failed, grey not in the log). "
                   "Seconds are the build time of that model. Edges come from Snowflake lineage, not from the dbt manifest, "
                   "and only show objects this role may see. Streamlit cannot click inside a graph, so the buttons above pick the model.")

        if focus:
            short = focus.split(".")[-1]
            st.divider()
            st.subheader(focus)
            info = fresh[fresh["MODEL"] == focus] if fresh is not None else pd.DataFrame()
            built = run_models[run_models["MODEL"] == focus] if len(run_models) else pd.DataFrame()
            m1, m2, m3, m4 = st.columns(4)
            m1.metric("Last build", built.iloc[0]["STATUS"] if len(built) else "not in last run log")
            m2.metric("Build time", f"{built.iloc[0]['SECONDS']:.1f} s" if len(built) and pd.notna(built.iloc[0]["SECONDS"]) else "n/a")
            m3.metric("Rows", f"{int(info.iloc[0]['ROW_COUNT']):,}" if len(info) and pd.notna(info.iloc[0]["ROW_COUNT"]) else "n/a")
            m4.metric("Type", str(info.iloc[0]["TYPE"]).title() if len(info) else "n/a")
            left, right = st.columns([1, 2])
            with left:
                st.caption("Neighbourhood: parents and children")
                st.graphviz_chart(build_dot(edges, run_models, focus=focus, zoom=True), use_container_width=True)
            with right:
                tab_src, tab_sql = st.tabs(["Model code (source)", "Compiled SQL (what ran)"])
                with tab_src:
                    sha, e1 = safe(load_deployed_commit)
                    paths, e2 = safe(load_model_paths, sha) if sha else (None, e1)
                    path = (paths or {}).get(short)
                    if e1 or e2:
                        panel_error(e1 or e2, "The model source")
                    elif not path:
                        st.info("No source file found for this model in the deployed commit.")
                    else:
                        code, e3 = safe(load_source, path)
                        if e3:
                            panel_error(e3, "The model source")
                        else:
                            st.code(code, language="sql", line_numbers=True)
                            jinja = re.findall(r"\{\{.*?\}\}|\{%.*?%\}", code, re.S)
                            st.caption(f"`{path.split('/dbt_project/')[-1]}` at commit `{sha[:8]}`, the commit the live dbt project was deployed from."
                                       + (f" Jinja in this file: {', '.join('`' + j + '`' for j in jinja)}." if jinja else " No Jinja in this file."))
                with tab_sql:
                    if not run_log_text:
                        st.info("No run log is available, so there is no compiled SQL to show.")
                    else:
                        stmts = parse_statements(run_log_text).get(short, [])
                        if not stmts:
                            st.info("The last run log has no statement for this model.")
                        else:
                            st.code(stmts[0], language="sql", line_numbers=True)
                            st.caption("The statement dbt sent to Snowflake in the last run: `ref()` and `source()` are already replaced by "
                                       "table names, and it is wrapped in the materialization (`create or replace ... as`). "
                                       "Copy it into a worksheet to reproduce or debug the model.")
                            for extra in stmts[1:]:
                                st.code(extra, language="sql")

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
