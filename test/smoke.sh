#!/bin/bash
# smoke.sh — the real runtime gate. Builds nothing by default; runs the assembled image Cloudron-style
# against a throwaway Postgres on a container network, then asserts the package contract:
#   - all four services (clickhouse, quickwit, app-server, frontend) reach RUNNING, as the cloudron user
#   - /sign-in (the healthCheckPath) returns 200 with NO auth, after the on-boot PG + ClickHouse migrations
#   - AEAD_SECRET_KEY is exactly 64 hex and never leaks into the logs (data-loss-critical secret)
#   - ClickHouse runs in UTC; the app-server OTLP/REST port answers
# Usage: test/smoke.sh [IMAGE]   (default ghcr.io/orcvole/laminar:dev). ENGINE=docker to use docker.
set -uo pipefail

IMAGE="${1:-ghcr.io/orcvole/laminar:dev}"
ENGINE="${ENGINE:-podman}"
NET=lmnr-smoke-net; VOL=lmnr-smoke-data; PG=lmnr-smoke-pg; APP=lmnr-smoke-app
PGPASS="pg$(date +%s 2>/dev/null || echo 12345)x"
fails=0; ok(){ echo "PASS: $*"; }; bad(){ echo "FAIL: $*"; fails=$((fails+1)); }

cleanup(){ $ENGINE rm -f $APP $PG >/dev/null 2>&1; $ENGINE volume rm $VOL >/dev/null 2>&1; $ENGINE network rm $NET >/dev/null 2>&1; }
trap cleanup EXIT; cleanup

echo "=== smoke: image=${IMAGE} engine=${ENGINE} ==="
$ENGINE network create $NET >/dev/null
$ENGINE volume create $VOL >/dev/null
$ENGINE run -d --name $PG --network $NET -e POSTGRES_USER=laminar -e POSTGRES_PASSWORD="$PGPASS" -e POSTGRES_DB=laminar docker.io/library/postgres:16 >/dev/null
sleep 8
$ENGINE run -d --name $APP --network $NET -p 15667:5667 -v $VOL:/app/data \
  -e CLOUDRON=1 \
  -e CLOUDRON_POSTGRESQL_URL="postgres://laminar:${PGPASS}@${PG}:5432/laminar" \
  -e CLOUDRON_POSTGRESQL_USERNAME=laminar \
  -e CLOUDRON_POSTGRESQL_PASSWORD="$PGPASS" \
  -e CLOUDRON_POSTGRESQL_HOST="$PG" \
  -e CLOUDRON_POSTGRESQL_PORT=5432 \
  -e CLOUDRON_POSTGRESQL_DATABASE=laminar \
  -e CLOUDRON_APP_ORIGIN="http://localhost:15667" \
  -e LAMINAR_INGEST_FQDN="localhost:15667" \
  "$IMAGE" >/dev/null

# 1. health: /sign-in 200 (first boot runs PG + ClickHouse migrations; allow ~6 min). -m caps each poll.
hc=0
for i in $(seq 1 120); do
  code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://localhost:15667/sign-in 2>/dev/null || echo 000)
  [ "$code" = "200" ] && { hc=1; ok "/sign-in 200 (health)"; break; }
  sleep 3
done
[ "$hc" = 1 ] || { bad "/sign-in never 200 (last code=$code)"; $ENGINE logs --tail 80 $APP; exit 1; }

# 2. all four services RUNNING
st=$($ENGINE exec $APP supervisorctl -c /etc/supervisor/supervisord.conf status 2>/dev/null)
for svc in clickhouse quickwit app-server frontend; do
  echo "$st" | grep -qE "^${svc}[[:space:]]+RUNNING" && ok "service ${svc} RUNNING" || bad "service ${svc} not RUNNING"
done

# 3. services run as the unprivileged cloudron user
# `grep -vc` prints 0 AND EXITS 1 when nothing matches, so `|| echo 1` fired on the success case and
# nonroot became the two lines "0\n1" -- the assertion could only fail, and its message printed as a
# truncated "(0". Measured 2026-09-02. Take the count from the first line and treat an empty capture
# (exec failed, container gone) as a failure, which is the case the `|| echo 1` was really for.
nonroot=$($ENGINE exec $APP sh -c 'ps -eo user,comm 2>/dev/null | grep -E "clickhouse|quickwit|app-server|node" | grep -vc cloudron' 2>/dev/null | head -1)
[ -n "$nonroot" ] || nonroot=1
[ "$nonroot" = 0 ] && ok "services run as cloudron" || bad "some service not running as cloudron ($nonroot non-cloudron)"

# 4. AEAD_SECRET_KEY 64 hex + not in logs
klen=$($ENGINE exec $APP sh -c '. /app/data/.secrets/secrets.env; printf %s "$AEAD_SECRET_KEY" | wc -c' 2>/dev/null)
[ "$klen" = 64 ] && ok "AEAD_SECRET_KEY is 64 hex" || bad "AEAD_SECRET_KEY length=$klen (want 64)"
ek=$($ENGINE exec $APP sh -c '. /app/data/.secrets/secrets.env; printf %s "$AEAD_SECRET_KEY"' 2>/dev/null)
$ENGINE logs $APP 2>&1 | grep -qF "$ek" && bad "AEAD_SECRET_KEY leaked into logs" || ok "no AEAD_SECRET_KEY in logs"

# 5. ClickHouse runs in UTC (Laminar's spans views assume it)
tz=$($ENGINE exec $APP sh -c '. /app/data/.secrets/secrets.env; curl -s "http://localhost:8123/?user=laminar&password=${CLICKHOUSE_PASSWORD}" --data-binary "SELECT timezone()"' 2>/dev/null)
[ "$tz" = "UTC" ] && ok "ClickHouse timezone is UTC" || bad "ClickHouse timezone='$tz' (want UTC)"

# 6. app-server OTLP/REST port is up (a POST without an API key is rejected, not connection-refused)
code=$($ENGINE exec $APP sh -c 'curl -s -m 5 -o /dev/null -w "%{http_code}" -X POST http://localhost:8000/v1/traces' 2>/dev/null || echo 000)
{ [ -n "$code" ] && [ "$code" != "000" ]; } && ok "app-server :8000 answers OTLP path (HTTP $code)" || bad "app-server :8000 unreachable"

# 7. the Quickwit search indexes exist (frontend creates them at boot from lib/quickwit/indexes; 0.3.0 fix)
for ix in spans_v2 events signal_events; do
  code=$($ENGINE exec $APP sh -c "curl -s -m 5 -o /dev/null -w '%{http_code}' http://localhost:7280/api/v1/indexes/$ix" 2>/dev/null || echo 000)
  [ "$code" = 200 ] && ok "Quickwit index $ix exists" || bad "Quickwit index $ix missing (HTTP $code)"
done

# 8. the query views behind the evaluation, dataset and signal pages answer. Upstream 0.3.5 drops the name
#    dictionaries they read when its PostgreSQL engine is unconfigured, as here, and nothing above notices
#    (conf/clickhouse/cloudron_entity_dictionary.xml). One row goes into each underlying table, then every view
#    has to count it and return it in full, as the read-only SQL user.
chq() { $ENGINE exec -i $APP sh -c '. /app/data/.secrets/secrets.env
  if [ "$1" = ro ]; then u=laminar_ro; p=$CLICKHOUSE_RO_PASSWORD; else u=laminar; p=$CLICKHOUSE_PASSWORD; fi
  curl -sS -m 60 "http://localhost:8123/?user=$u&password=$p" --data-binary @-' sh "$1" 2>&1; }
P=00000000-0000-0000-0000-0000000000a1
E=00000000-0000-0000-0000-0000000000e1
seed=$(
  echo "INSERT INTO signal_events (id, project_id, signal_id, trace_id, run_id, name, payload, timestamp) SELECT generateUUIDv4(), '$P', generateUUIDv4(), generateUUIDv4(), generateUUIDv4(), 'smoke', '{}', now64(9)" | chq rw
  echo "INSERT INTO dataset_datapoints (id, dataset_id, project_id, data, target, metadata) SELECT generateUUIDv4(), generateUUIDv4(), '$P', '{}', '{}', '{}'" | chq rw
  echo "INSERT INTO evaluation_datapoints (id, evaluation_id, project_id, trace_id, updated_at, group_id, data) SELECT generateUUIDv4(), '$E', '$P', generateUUIDv4(), now64(9), 'smoke-group', '{}'" | chq rw
)
[ -z "$seed" ] && ok "seeded one row per view table" || bad "seeding failed: ${seed:0:300}"
for view in \
  "signal_events_v0(project_id='$P', signal_ids=[])" \
  "signal_events_all_v0(project_id='$P', signal_ids=[])" \
  "dataset_datapoints_v0(project_id='$P')" \
  "dataset_datapoint_versions_v0(project_id='$P')" \
  "evaluation_datapoints_v0(project_id='$P', min_start_time='2000-01-01 00:00:00', max_start_time='2100-01-01 00:00:00', eval_ids=[])"; do
  n=$(echo "SELECT count() FROM $view" | chq ro)
  row=$(echo "SELECT * FROM $view LIMIT 1 FORMAT JSONEachRow" | chq ro)
  if [[ "$n" =~ ^[1-9][0-9]*$ ]] && [[ "$row" == "{"* ]]; then ok "view ${view%%(*} answers (count $n, full row)"
  else bad "view ${view%%(*} does not answer: count='${n:0:200}' row='${row:0:200}'"; fi
done
g=$(echo "SELECT group_id FROM evaluation_datapoints_v0(project_id='$P', min_start_time='2000-01-01 00:00:00', max_start_time='2100-01-01 00:00:00', eval_ids=[]) LIMIT 1" | chq ro)
[ "$g" = smoke-group ] && ok "evaluation group_id falls back to the stored value" || bad "evaluation group_id is '${g:0:200}' (want smoke-group)"
# Any other dictionary a view names must exist too, so a new one cannot go unnoticed.
named=$(chq rw <<'SQL'
SELECT DISTINCT arrayJoin(extractAll(create_table_query, 'dict[A-Z][A-Za-z]*\\(\'([A-Za-z0-9_.]+)\''))
FROM system.tables WHERE database = 'default' FORMAT TSV
SQL
)
have=$(echo "SELECT name FROM system.dictionaries UNION ALL SELECT concat(database, '.', name) FROM system.dictionaries WHERE database != '' FORMAT TSV" | chq rw)
missing=$(for d in $named; do grep -qxF "$d" <<<"$have" || printf '%s ' "$d"; done)
if grep -qxF signals_dict <<<"$named" && [ -z "$missing" ]; then ok "every dictionary the views name exists"
else bad "views name missing dictionaries: '${missing}' (found names: $(echo $named | head -c 300))"; fi

echo "=== smoke result: $fails failure(s) ==="
exit $((fails > 0 ? 1 : 0))
