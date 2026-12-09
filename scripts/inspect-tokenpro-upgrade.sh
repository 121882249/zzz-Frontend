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
\echo USER_BALANCE
SELECT id, status, balance, frozen_balance, total_recharged, updated_at
FROM public.users WHERE id = :uid;

\echo ERROR_COUNTS_LAST_SEVEN_DAYS
SELECT status_code, error_phase, error_owner, upstream_status_code, left(error_message,150) AS message,
       api_key_id, group_id, account_id, COALESCE(NULLIF(requested_model,''),NULLIF(model,'')) AS model,
       COALESCE(inbound_endpoint,request_path) AS endpoint, COUNT(*) AS count,
       MIN(created_at) AS first_seen, MAX(created_at) AS last_seen
FROM public.ops_error_logs WHERE user_id = :uid AND created_at > now() - interval '7 days' AND status_code >= 400
GROUP BY 1,2,3,4,5,6,7,8,9,10 ORDER BY max(created_at) DESC LIMIT 35;

\echo ERROR_DETAILS
SELECT e.created_at, e.id, e.request_id, e.api_key_id, k.name AS key_name,e.group_id,g.name AS group_name,
       e.account_id,a.name AS account_name,e.status_code,e.upstream_status_code,e.error_phase,e.error_owner,
       COALESCE(NULLIF(e.requested_model,''),NULLIF(e.model,'')) AS model,
       COALESCE(e.inbound_endpoint,e.request_path) AS endpoint,
       left(e.error_message,230) AS message,left(e.upstream_error_message,180) AS upstream_message,
       (regexp_match(COALESCE(e.error_body,''), '"(?:code|type)"\s*:\s*"([A-Za-z0-9_]+)"'))[1] AS code,
       jsonb_array_length(CASE WHEN jsonb_typeof(e.upstream_errors)='array' THEN e.upstream_errors ELSE '[]'::jsonb END) AS upstream_attempts
FROM public.ops_error_logs e
LEFT JOIN public.api_keys k ON e.api_key_id=k.id
LEFT JOIN public.groups g ON e.group_id=g.id
LEFT JOIN public.accounts a ON e.account_id=a.id
WHERE e.user_id = :uid AND e.created_at > now() - interval '7 days' AND e.status_code >= 400
ORDER BY (e.status_code=402 OR COALESCE(e.error_message,'') ~* '(balance|fund|credit|余额|欠费)') DESC, e.created_at DESC LIMIT 18;

\echo SUCCESS_TIMELINE
SELECT u.created_at,u.api_key_id,u.group_id,g.name AS group_name,u.account_id,u.model,u.inbound_endpoint,u.billing_mode,u.actual_cost
FROM public.usage_logs u LEFT JOIN public.groups g ON g.id=u.group_id
WHERE u.user_id = :uid ORDER BY u.created_at DESC LIMIT 14;

\echo KEY_LIMITS
SELECT k.id,k.name,k.key_type,k.status,k.group_id,g.name AS group_name,g.subscription_type,
       k.quota,k.quota_used,k.rate_limit_5h,k.usage_5h,k.rate_limit_1d,k.usage_1d,k.rate_limit_7d,k.usage_7d,k.expires_at,k.last_used_at
FROM public.api_keys k LEFT JOIN public.groups g ON k.group_id=g.id WHERE k.user_id=:uid AND k.deleted_at IS NULL
ORDER BY k.last_used_at DESC NULLS LAST LIMIT 20;

\echo SUBSCRIPTIONS
SELECT s.group_id,g.name,s.status,s.expires_at,s.daily_usage_usd,s.weekly_usage_usd,s.monthly_usage_usd,
       g.daily_limit_usd,g.weekly_limit_usd,g.monthly_limit_usd
FROM public.user_subscriptions s LEFT JOIN public.groups g ON g.id=s.group_id
WHERE s.user_id=:uid AND s.deleted_at IS NULL ORDER BY s.expires_at DESC LIMIT 10;

\echo RECENT_BALANCE_EVENTS
SELECT id,order_type,status,amount,bonus_amount,refund_amount,created_at,paid_at,completed_at
FROM public.payment_orders WHERE user_id=:uid ORDER BY created_at DESC LIMIT 10;
SELECT type,value,used_at FROM public.redeem_codes WHERE used_by=:uid ORDER BY used_at DESC NULLS LAST LIMIT 12;
SQL

printf '%s\n' RUNTIME_BALANCE_AND_CACHE
redis_db="$(docker exec "$app" printenv REDIS_DB || true)"
redis_db="${redis_db:-0}"
[[ "$redis_db" =~ ^[0-9]+$ ]]
docker exec "$redis" sh -ceu '
  if [ -n "${REDIS_PASSWORD:-}" ]; then export REDISCLI_AUTH="$REDIS_PASSWORD"; fi
  echo "Redis database: $1"
  redis-cli -n "$1" --raw GET "billing:balance:$2"
  redis-cli -n "$1" --raw TTL "billing:balance:$2"
' sh "$redis_db" "$uid"
docker exec "$app" sh -c '
  printf "Billing reserve environment override: %s\n" "${BILLING_MINIMUM_BALANCE_RESERVE:-unset}"
  for file in /app/data/config.yaml /app/config.yaml /etc/sub2api/config.yaml; do
    if [ -r "$file" ]; then grep -E "^ *minimum_balance_reserve:" "$file" || true; fi
  done
'
