#!/usr/bin/env bash
# Multi-cluster scaling demo for WH_ANALYTICS_L (1-3 clusters, STANDARD policy).
#
# Fires CONCURRENCY compute-heavy queries as the analyst role. When the
# warehouse is saturated, further queries queue and Snowflake starts extra
# clusters; when the load ends they shut down again. Evidence comes from the
# query history: the CLUSTER_NUMBER each query actually ran on.
#
# SYSTEM$WAIT is NOT usable for this: it runs in the cloud services layer and
# never occupies a warehouse slot, so nothing queues and nothing scales.
#
# Cost guard: every query has a 120 s statement timeout. Expect roughly
# 1 credit (up to 3 Large clusters for a couple of minutes), well inside the
# 8-credit RM_WH_ANALYTICS_L monitor.
#
# Requires .env (SNOWFLAKE_ACCOUNT, SNOWFLAKE_ADMIN, SNOWFLAKE_PV_ADMIN_KEY_PATH)
# and the snow CLI. Run from the repository root:
#   scripts/04_multicluster_demo.sh [concurrency] [pairs_in_thousands]
set -uo pipefail
cd "$(dirname "$0")/.."

CONCURRENCY="${1:-20}"
PAIRS_K="${2:-4}"          # right side of the cross join: PAIRS_K * 1000 rows

set -a; . ./.env; set +a
SNOW=(snow sql -x --account "$SNOWFLAKE_ACCOUNT" --user "$SNOWFLAKE_ADMIN"
      --authenticator SNOWFLAKE_JWT --private-key-file "$SNOWFLAKE_PV_ADMIN_KEY_PATH")

# ~100k x PAIRS_K*1000 MD5 evaluations per query: real compute on the warehouse.
HEAVY="SELECT COUNT(*) FROM (SELECT a.TRANSACTION_ID AS A, b.TRANSACTION_ID AS B FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS a CROSS JOIN (SELECT TRANSACTION_ID FROM FINTECH_PROD.GOLD.FCT_TRANSACTIONS LIMIT $((PAIRS_K * 1000))) b) WHERE MD5(A || B) LIKE 'abc%'"

START_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "Starting $CONCURRENCY concurrent heavy queries on WH_ANALYTICS_L at $START_TS..."
for i in $(seq 1 "$CONCURRENCY"); do
  "${SNOW[@]}" -q "USE SECONDARY ROLES NONE; USE ROLE RL_DATA_ANALYST; USE WAREHOUSE WH_ANALYTICS_L; ALTER SESSION SET STATEMENT_TIMEOUT_IN_SECONDS = 120; ALTER SESSION SET USE_CACHED_RESULT = FALSE; $HEAVY;" >/dev/null 2>&1 &
done

# Sample the warehouse while the load runs.
echo "time | started_clusters | running | queued"
for _ in $(seq 1 9); do
  sleep 10
  "${SNOW[@]}" --role ACCOUNTADMIN --format json -q "SHOW WAREHOUSES LIKE 'WH_ANALYTICS_L'" 2>/dev/null \
    | python3 -I -c "
import json, sys, datetime
r = json.load(sys.stdin)[0]
print(datetime.datetime.now().strftime('%H:%M:%S'), '|', r.get('started_clusters'), '|', r.get('running'), '|', r.get('queued'))
" 2>/dev/null || echo "(sample failed)"
done

wait
echo
echo "Clusters used by the demo queries (from query history):"
"${SNOW[@]}" --role ACCOUNTADMIN --warehouse WH_SECURITY_XS --database FINTECH_PROD -q "
SELECT COALESCE(CLUSTER_NUMBER::STRING, 'n/a') AS CLUSTER_NUMBER,
       COUNT(*) AS QUERIES,
       ROUND(AVG(QUEUED_OVERLOAD_TIME)) AS AVG_QUEUED_MS,
       ROUND(AVG(TOTAL_ELAPSED_TIME)) AS AVG_ELAPSED_MS
FROM TABLE(INFORMATION_SCHEMA.QUERY_HISTORY_BY_WAREHOUSE(
       WAREHOUSE_NAME => 'WH_ANALYTICS_L',
       END_TIME_RANGE_START => TO_TIMESTAMP_LTZ('$START_TS'),
       RESULT_LIMIT => 1000))
WHERE QUERY_TEXT ILIKE '%MD5(A || B)%'
GROUP BY 1 ORDER BY 1" 2>&1 | grep -E "^\||^\+" | cut -c1-120

echo "Load finished. The warehouse suspends itself after 60s of inactivity."
