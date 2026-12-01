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

\echo USER_AND_KEYS
SELECT u.id, u.status, u.restrict_public_groups, (u.balance > 0) AS positive_balance,
       k.id AS key_id, k.name, k.key_type, k.status AS key_status, k.group_id, k.expires_at, k.last_used_at
FROM users u LEFT JOIN api_keys k ON k.user_id = u.id AND k.deleted_at IS NULL WHERE u.id = :uid;

\echo RECENT_FAILURES
SELECT status_code, error_phase, error_type, account_id, group_id, api_key_id, upstream_status_code,
       COALESCE(NULLIF(requested_model,''), NULLIF(model,'')) AS requested,
       position('no_available_group' in COALESCE(error_body,''))>0 AS no_available_group,
       count(*) AS count, min(created_at) AS first_seen, max(created_at) AS last_seen
FROM ops_error_logs
WHERE user_id = :uid AND created_at > now() - interval '24 hours' AND status_code >= 400
GROUP BY 1,2,3,4,5,6,7,8,9 ORDER BY count DESC LIMIT 25;

\echo RECENT_503_DETAILS
SELECT id, request_id, created_at, COALESCE(inbound_endpoint, request_path) AS endpoint, left(user_agent,120) AS client,
       upstream_status_code, jsonb_array_length(CASE WHEN jsonb_typeof(upstream_errors)='array' THEN upstream_errors ELSE '[]'::jsonb END) AS upstream_attempts
FROM ops_error_logs WHERE user_id = :uid AND status_code = 503 AND created_at > now() - interval '24 hours'
ORDER BY created_at DESC LIMIT 8;

\echo ENTITLEMENTS
SELECT s.group_id, g.name, g.status AS group_status, g.deleted_at AS group_deleted_at,
       s.status AS subscription_status, s.starts_at, s.expires_at, s.deleted_at,
       (s.status='active' AND s.expires_at>now() AND s.deleted_at IS NULL) AS active
FROM user_subscriptions s LEFT JOIN groups g ON g.id = s.group_id WHERE s.user_id = :uid
ORDER BY s.expires_at DESC LIMIT 20;
SELECT a.group_id, g.name, g.status, g.subscription_type, g.deleted_at
FROM user_allowed_groups a LEFT JOIN groups g ON a.group_id = g.id WHERE a.user_id = :uid;

\echo MOST_RECENT_SUCCESSES
SELECT l.created_at, l.api_key_id, l.group_id, g.name AS group_name, l.account_id, l.model, l.requested_model, l.inbound_endpoint
FROM usage_logs l LEFT JOIN groups g ON g.id = l.group_id
WHERE l.user_id = :uid ORDER BY l.created_at DESC LIMIT 12;

\echo RECENT_SUCCESS_GROUPS
SELECT g.id,g.name,g.platform,g.status,g.subscription_type,g.is_exclusive,g.deleted_at,g.model_allowlist,
       count(a.id) FILTER (WHERE a.deleted_at IS NULL AND a.status='active' AND a.schedulable
         AND COALESCE(a.rate_limit_reset_at,now())<=now() AND COALESCE(a.overload_until,now())<=now()
         AND COALESCE(a.temp_unschedulable_until,now())<=now()) AS available_accounts
FROM groups g LEFT JOIN account_groups ag ON g.id = ag.group_id LEFT JOIN accounts a ON a.id = ag.account_id
WHERE g.id IN (
  SELECT l.group_id FROM (SELECT group_id FROM usage_logs WHERE user_id = :uid ORDER BY created_at DESC LIMIT 100) l
  UNION SELECT group_id FROM user_subscriptions WHERE user_id = :uid
  UNION SELECT group_id FROM api_keys WHERE user_id = :uid AND deleted_at IS NULL
) GROUP BY g.id ORDER BY g.id;

\echo RELATED_GATEWAY_LOGS
WITH recent AS (
  SELECT request_id FROM ops_error_logs
  WHERE user_id = :uid AND status_code = 503 AND created_at > now() - interval '24 hours'
  ORDER BY created_at DESC LIMIT 8
)
SELECT DISTINCT l.component, left(l.message,150) AS event, l.model, l.extra->>'group_id' AS group_id, l.extra->>'status_code' AS status
FROM ops_system_logs l JOIN recent e ON e.request_id = l.request_id
WHERE l.created_at > now() - interval '24 hours'
LIMIT 25;
ROLLBACK;
SQL
