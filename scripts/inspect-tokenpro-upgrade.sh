#!/usr/bin/env bash
set -euo pipefail

email="${1:?email required}"
[[ "$email" =~ ^[[:alnum:]._%+-]+@[[:alnum:].-]+$ ]]
db=sub2api-postgres
redis=sub2api-redis
app=sub2api
project() { docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$1"; }
[[ "$(project "$db")" == sub2api-deploy && "$(project "$redis")" == sub2api-deploy && "$(project "$app")" == sub2api-deploy ]]

run_db() {
  docker exec -i "$db" sh -ceu '
    export PGPASSWORD=${POSTGRES_PASSWORD:-}
    export PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=9000"
    exec psql -X -v ON_ERROR_STOP=1 -P pager=off -P null="-" -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}" "$@"
  ' psql "$@"
}

uid="$(run_db -qAt -v "mail=$email" <<'SQL'
SELECT id FROM public.users WHERE lower(email) = lower(:'mail') AND deleted_at IS NULL;
SQL
)"
[[ "$uid" =~ ^[0-9]+$ ]] || { echo 'No unique active user record for supplied mailbox'; exit 1; }

run_db -v "uid=$uid" <<'SQL'
SET TIME ZONE 'Asia/Shanghai';
\echo GATEWAY_BILLING_LOGS
SELECT created_at,component,left(message,240) AS message,request_id,model
FROM public.ops_system_logs
WHERE created_at > now() - interval '7 days'
AND (user_id=:uid OR message ~ ('inflight reservation rejected: user=' || :uid || ' '))
AND (message ILIKE '%billing_eligibility_check_failed%' OR message ILIKE '%inflight_reservation_rejected%' OR message ILIKE '%inflight reservation rejected:%')
ORDER BY created_at DESC LIMIT 30;

\echo RECENT_RECHARGE_AND_CALLS
WITH latest_recharge AS (
  SELECT max(completed_at) AS ts FROM public.payment_orders WHERE user_id=:uid AND order_type='balance' AND status='COMPLETED'
), successes AS (
  SELECT count(*) AS count, max(created_at) AS latest, sum(actual_cost) AS cost FROM public.usage_logs
  WHERE user_id=:uid AND created_at > (SELECT ts FROM latest_recharge)
), errors AS (
  SELECT count(*) AS count, max(created_at) AS latest FROM public.ops_error_logs
  WHERE user_id=:uid AND created_at > (SELECT ts FROM latest_recharge)
  AND status_code=403 AND COALESCE(error_message,'') ILIKE '%insufficient balance%'
)
SELECT latest_recharge.ts AS credited_at, successes.count AS successes_since, successes.latest AS last_success,
       successes.cost AS spend_since, errors.count AS balance_rejects_since, errors.latest AS last_balance_reject
FROM latest_recharge, successes, errors;
SQL

cutoff="$(run_db -qAt -v "uid=$uid" <<'SQL'
SELECT to_char((max(created_at) - interval '4 minutes') AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"')
FROM public.ops_error_logs WHERE user_id=:uid AND created_at > now() - interval '7 days'
  AND status_code=403 AND COALESCE(error_message,'') ILIKE '%insufficient balance%';
SQL
)"
latest="$(run_db -qAt -v "uid=$uid" <<'SQL'
SELECT to_char((max(created_at) + interval '4 minutes') AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"')
FROM public.ops_error_logs WHERE user_id=:uid AND created_at > now() - interval '7 days'
  AND status_code=403 AND COALESCE(error_message,'') ILIKE '%insufficient balance%';
SQL
)"
request_ids="$(run_db -qAt -v "uid=$uid" <<'SQL'
SELECT string_agg(request_id, ',') FROM
  (SELECT request_id FROM public.ops_error_logs
   WHERE user_id=:uid AND created_at > now() - interval '7 days'
     AND status_code=403 AND COALESCE(error_message,'') ILIKE '%insufficient balance%'
   ORDER BY created_at DESC LIMIT 18) t;
SQL
)"
if [ -n "$cutoff" ] && [ -n "$latest" ]; then
  printf '%s\n' APPLICATION_LOGS_FOR_AFFECTED_REQUESTS
  docker logs --since "$cutoff" --until "$latest" "$app" 2>&1 | python3 -c '
import json, re, sys

user_id, request_ids = sys.argv[1], set(sys.argv[2].split(","))
reservation = re.compile(r"inflight reservation rejected: user=" + re.escape(user_id) + r" balance=[-0-9.]+ inflight=[-0-9.]+ estimate=[-0-9.]+")
markers = ("openai.inflight_reservation_rejected", "openai.billing_eligibility_check_failed")
hits = 0
for line in sys.stdin:
    matched = reservation.search(line)
    if matched:
        print(line[:24].rstrip(), matched[0])
        hits += 1
    if any(marker in line for marker in markers) and any(rid and rid in line for rid in request_ids):
        for key in ("message", "msg"):
            try:
                data = json.loads(line[line.index("{"):])
                print(json.dumps({field: data[field] for field in ("ts","time","request_id","component",key,"model","user_id") if field in data}, ensure_ascii=False))
                break
            except (ValueError, TypeError):
                continue
        hits += 1
print("matching log lines:", hits)
' "$uid" "$request_ids"
fi
