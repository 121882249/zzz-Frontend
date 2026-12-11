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
\echo JOIN_CLIENT_REQUESTS
SELECT e.created_at,e.request_id,e.client_request_id,e.requested_model,u.created_at as charged_at
FROM ops_error_logs e LEFT JOIN usage_logs u ON u.user_id=e.user_id AND u.request_id=('client:' || e.client_request_id)
WHERE e.user_id=:uid AND e.status_code=409 AND e.created_at>now()-interval '48 hours' ORDER BY e.created_at;
\echo STORED_GATEWAY_LOGS
SELECT created_at,request_id,client_request_id,component,left(message,100) as message,model,
       level
FROM public.ops_system_logs WHERE user_id=:uid
AND created_at BETWEEN (SELECT min(created_at)-interval '4 minutes' FROM ops_error_logs WHERE user_id=:uid AND status_code=409 AND created_at>now()-interval '48 hours')
AND (SELECT max(created_at)+interval '4 minutes' FROM ops_error_logs WHERE user_id=:uid AND status_code=409 AND created_at>now()-interval '48 hours')
AND (message LIKE 'tokenpro.%' OR message ILIKE '%request%completed%')
ORDER BY created_at LIMIT 85;
SQL
