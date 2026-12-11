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
\echo RECENT_CONFLICTS_AND_IMAGE_ERRORS
SELECT created_at,status_code,error_phase,error_owner,request_id,api_key_id,group_id,account_id,inbound_endpoint,
       requested_model,left(user_agent,90) AS client,
       CASE WHEN error_message LIKE '%上一张图片%' THEN 'chat_image_turn_conflict'
            WHEN error_message ILIKE '%image%turn%conflict%' THEN 'native_image_turn_conflict'
            WHEN error_message ILIKE '%insufficient balance%' THEN 'insufficient_balance'
            ELSE left(error_message,150) END AS reason
FROM public.ops_error_logs WHERE user_id=:uid AND created_at > now() - interval '48 hours'
ORDER BY created_at DESC LIMIT 45;
\echo RECENT_IMAGE_USAGE
SELECT created_at,request_id,api_key_id,group_id,model,requested_model,account_id,image_count,actual_cost,inbound_endpoint
FROM public.usage_logs WHERE user_id=:uid AND image_count>0 AND created_at > now() - interval '48 hours'
ORDER BY created_at DESC LIMIT 30;
\echo LAST_ACTIVITY
SELECT created_at,request_id,api_key_id,group_id,model,requested_model,inbound_endpoint
FROM public.usage_logs WHERE user_id=:uid AND created_at > now() - interval '24 hours'
ORDER BY created_at DESC LIMIT 12;
\echo CROSS_USER_409
SELECT count(*) AS requests,count(DISTINCT user_id) AS users,min(created_at),max(created_at)
FROM public.ops_error_logs WHERE status_code=409 AND created_at > now() - interval '24 hours'
AND (error_message LIKE '%上一张图片%' OR error_message ILIKE '%image%turn%conflict%');
SQL

docker inspect --format '{{.Config.Image}}' "$app"
redis_db="$(docker exec "$app" printenv REDIS_DB || true)"
printf 'REDIS_ACTIVE_RECEIPTS\n'
docker exec "$redis" redis-cli --raw -n "${redis_db:-0}" --scan --pattern "tokenpro:image-turn:v2:$uid:*:receipt:active" |
while IFS= read -r key; do
  ttl="$(docker exec "$redis" redis-cli --raw -n "${redis_db:-0}" TTL "$key")"
  turn="$(printf '%s' "$key" | sha256sum | cut -c1-12)"
  docker exec "$redis" redis-cli --raw -n "${redis_db:-0}" GET "$key" |
    python3 -c 'import json,sys; s=sys.stdin.read().strip(); d=json.loads(s) if s else {}; print(sys.argv[1],sys.argv[2],*(d.get(k) for k in ("state","action","call_id")))' "$turn" "$ttl"
done

ids="$(run_db -qAt -v "uid=$uid" <<'SQL'
SELECT string_agg(request_id, ',') FROM (
  SELECT request_id FROM public.ops_error_logs WHERE user_id=:uid AND created_at>now()-interval '24 hours' AND status_code=409
  UNION SELECT request_id FROM public.usage_logs WHERE user_id=:uid AND created_at>now()-interval '24 hours' AND image_count>0
) t;
SQL
)"
if [ -n "$ids" ]; then
  printf 'APP_REQUEST_LOGS\n'
  docker logs --since 24h "$app" 2>&1 | python3 -c '
import json,re,sys
pattern=re.compile("|".join(re.escape(s) for s in sys.argv[1].split(",") if s))
for line in sys.stdin:
    hit=pattern.search(line)
    if hit and ("tokenpro" in line or "request completed" in line or "http.access" in line):
        try:
            d=json.loads(line[line.index("{"):])
        except (ValueError,TypeError):
            print(line[:26].strip(), hit[0])
            continue
        print(json.dumps({k:d[k] for k in ("ts","time","level","msg","message","request_id","component","mode","status","status_code","duration","model","requested_model","user_id","path") if k in d},ensure_ascii=False))
' "$ids" | tail -100
fi
