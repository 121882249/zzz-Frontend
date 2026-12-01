#!/usr/bin/env bash
set -euo pipefail
subject="${1:?user id required}"
[[ "$subject" =~ ^[0-9]{1,12}$ ]]
db=sub2api-postgres
[[ "$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$db")" == sub2api-deploy ]]
docker exec -i "$db" sh -ceu '
  export PGPASSWORD=${POSTGRES_PASSWORD:-}
  exec psql -X -v ON_ERROR_STOP=1 -P pager=off -P null="-" -v "uid=$1" -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"
' psql "$subject" <<'SQL'
BEGIN READ ONLY;
SET LOCAL statement_timeout = '9s';
SET LOCAL TIME ZONE 'Asia/Shanghai';

\echo SUCCESS_TIMELINE
SELECT CASE WHEN created_at < '2026-12-01 12:54:53+08' THEN 'before'
            WHEN created_at < '2026-12-01 12:58:14+08' THEN 'during' ELSE 'after' END AS interval,
       group_id, COALESCE(requested_model,model) AS model, count(*) AS count, min(created_at), max(created_at),
       left(user_agent,105) AS client
FROM usage_logs
WHERE user_id = :uid AND created_at >= '2026-12-01 12:30:00+08'
GROUP BY 1,2,3,7 ORDER BY min(created_at) LIMIT 30;

\echo GROUP_16_DURING_INCIDENT
SELECT COALESCE(requested_model,model) AS model, count(*) AS successful_requests,
       count(DISTINCT account_id) AS accounts
FROM usage_logs
WHERE group_id = 16 AND created_at BETWEEN '2026-12-01 12:54:53+08' AND '2026-12-01 12:58:14+08'
GROUP BY 1 ORDER BY count(*) DESC LIMIT 15;

\echo ROUTING_CONFIG_AUDIT
SELECT created_at, action, method, substring(path FROM '^[^?]+') AS endpoint, status_code
FROM audit_logs WHERE created_at BETWEEN '2026-12-01 12:45:00+08' AND '2026-12-01 13:03:00+08'
  AND (
    (path ~ '^/api/v1/admin/(groups|accounts|channels|subscriptions|settings|users)(/|$)' AND method IN ('POST','PUT','PATCH','DELETE'))
    OR (actor_user_id = :uid AND method IN ('POST','PUT','PATCH','DELETE'))
  )
ORDER BY created_at LIMIT 45;

ROLLBACK;
SQL

printf '%s\n' APPLICATION_LOG_FIELDS
request_ids="$(docker exec -i "$db" sh -ceu '
  export PGPASSWORD=${POSTGRES_PASSWORD:-}
  exec psql -X -qAt -v ON_ERROR_STOP=1 -v "uid=$1" -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"
' psql "$subject" <<'SQL'
BEGIN READ ONLY;
SELECT string_agg(request_id, ',') FROM
  (SELECT request_id FROM ops_error_logs WHERE user_id = :uid AND status_code=503
   AND created_at BETWEEN '2026-12-01 12:54:50+08' AND '2026-12-01 12:58:16+08'
   ORDER BY created_at DESC LIMIT 4) t;
COMMIT;
SQL
)"
docker logs --since 2026-12-01T04:54:50Z --until 2026-12-01T04:58:16Z sub2api 2>&1 |
  python3 -c '
import json, sys
ids = set(sys.argv[1].split(","))
fields = ("component", "status_code", "path", "group_id", "model", "requested_model", "request_id", "upstream_status_code")
for line in sys.stdin:
    if not any(rid and rid in line for rid in ids):
        continue
    for offset in (0, line.find("{")):
        if offset < 0:
            continue
        try:
            data = json.loads(line[offset:])
        except (ValueError, TypeError):
            continue
        if isinstance(data, dict):
            print(json.dumps({key: data[key] for key in fields if key in data}, ensure_ascii=False))
            break
' "$request_ids"
