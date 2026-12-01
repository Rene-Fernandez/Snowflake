#!/usr/bin/env bash
# Multi-cluster scaling demo for WH_ANALYTICS_L (1-3 clusters, STANDARD policy).
#
# Fires CONCURRENCY short queries as the analyst role. Once the warehouse's
# concurrency slots are full, further queries queue and Snowflake starts
# additional clusters; when the load ends they shut down again. A separate
# admin session samples SHOW WAREHOUSES while the load runs.
#
# Cost: up to 3 Large clusters for a minute or two (roughly 1 credit).
# Requires .env (SNOWFLAKE_ACCOUNT, SNOWFLAKE_ADMIN, SNOWFLAKE_PV_ADMIN_KEY_PATH)
# and the snow CLI. Run from the repository root:
#   scripts/04_multicluster_demo.sh [concurrency] [seconds_per_query]
set -uo pipefail
cd "$(dirname "$0")/.."

CONCURRENCY="${1:-20}"
HOLD_SECONDS="${2:-45}"

set -a; . ./.env; set +a
SNOW=(snow sql -x --account "$SNOWFLAKE_ACCOUNT" --user "$SNOWFLAKE_ADMIN"
      --authenticator SNOWFLAKE_JWT --private-key-file "$SNOWFLAKE_PV_ADMIN_KEY_PATH")

echo "Starting $CONCURRENCY concurrent ${HOLD_SECONDS}s queries on WH_ANALYTICS_L..."
for i in $(seq 1 "$CONCURRENCY"); do
  "${SNOW[@]}" -q "USE SECONDARY ROLES NONE; USE ROLE RL_DATA_ANALYST; USE WAREHOUSE WH_ANALYTICS_L; CALL SYSTEM\$WAIT($HOLD_SECONDS);" >/dev/null 2>&1 &
done

# Sample the warehouse while the load runs.
echo "time | started_clusters | running | queued"
for _ in $(seq 1 9); do
  sleep 10
  "${SNOW[@]}" --format json -q "SHOW WAREHOUSES LIKE 'WH_ANALYTICS_L'" 2>/dev/null \
    | python3 -I -c "
import json, sys, datetime
rows = json.load(sys.stdin)
r = rows[-1] if isinstance(rows, list) and rows and isinstance(rows[-1], dict) else rows
r = r[0] if isinstance(r, list) else r
print(datetime.datetime.now().strftime('%H:%M:%S'), '|', r.get('started_clusters'), '|', r.get('running'), '|', r.get('queued'))
" 2>/dev/null || echo "(sample failed)"
done

wait
echo "Load finished. The warehouse suspends itself after 60s of inactivity."
