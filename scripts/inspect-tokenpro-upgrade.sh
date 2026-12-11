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
\echo LATEST_PAID_IMAGE_AND_CONFLICT
SELECT (SELECT max(created_at) FROM public.usage_logs WHERE user_id=:uid AND image_count>0) latest_image,
       (SELECT max(created_at) FROM public.ops_error_logs WHERE user_id=:uid AND status_code=409) latest_conflict;
SQL
redis_db="$(docker exec "$app" printenv REDIS_DB || true)"
redis_ro() {
  docker exec "$redis" sh -c 'unset REDISCLI_AUTH; exec redis-cli "$@"' sh --raw -n "${redis_db:-0}" "$@"
}
active="$(redis_ro --scan --pattern "tokenpro:image-turn:v2:$uid:*:receipt:active")"
printf '%s\n' REDIS_ACTIVE_RECEIPT_STATES
if [ -z "$active" ]; then
  echo 'none'
else
  while IFS= read -r key; do
    ttl="$(redis_ro TTL "$key")"
    redis_ro GET "$key" |
      python3 -c 'import json,sys; s=sys.stdin.read().strip(); d=json.loads(s) if s else {}; print(sys.argv[1],d.get("state"))' "$ttl"
  done <<< "$active"
fi

window="$(run_db -qAt -v "uid=$uid" <<'SQL'
SELECT to_char((min(created_at) - interval '2 minutes') AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"'),
       to_char((max(created_at) + interval '3 minutes') AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"')
FROM public.ops_error_logs WHERE user_id=:uid AND created_at>now()-interval '48 hours' AND status_code=409;
SQL
)"
read -r since until <<< "${window/|/ }"
ids="$(run_db -qAt -v "uid=$uid" <<'SQL'
SELECT string_agg(identifier, ',') FROM (
 SELECT request_id AS identifier FROM public.ops_error_logs WHERE user_id=:uid AND created_at>now()-interval '48 hours' AND status_code=409
 UNION SELECT client_request_id FROM public.ops_error_logs WHERE user_id=:uid AND created_at>now()-interval '48 hours' AND status_code=409
 UNION SELECT replace(request_id, 'client:', '') FROM public.usage_logs WHERE user_id=:uid AND created_at>now()-interval '48 hours' AND image_count>0
) t;
SQL
)"
if [ -n "$since" ] && [ -n "$until" ] && [ -n "$ids" ]; then
  printf 'APP_REQUEST_LOGS\n'
  docker logs --since "$since" --until "$until" "$app" 2>&1 | python3 -c '
import json,re,sys
pattern=re.compile("|".join(re.escape(s) for s in sys.argv[1].split(",") if s))
for line in sys.stdin:
    hit=pattern.search(line)
    if not hit:
        continue
    start=line.find("{")
    if start<0:
        continue
    try:
        d=json.loads(line[start:])
    except (ValueError,TypeError):
        continue
    msg=str(d.get("msg",d.get("message", "")))
    print(line[:start].strip()[:150],hit[0],{k:d[k] for k in ("time","component","mode","status","status_code","duration_ms","model","path") if k in d},msg if re.fullmatch(r"[w. -]+",msg) else "")
' "$ids" | tail -60
fi
