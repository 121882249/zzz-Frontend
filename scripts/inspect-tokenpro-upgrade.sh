#!/usr/bin/env bash
set -euo pipefail

for container in sub2api-postgres pr7stage-postgres-1; do
  printf 'Database container %s\n' "$container"
  docker exec -i "$container" sh -ceu '
    export PGPASSWORD=${POSTGRES_PASSWORD:-}
    exec psql -X -v ON_ERROR_STOP=1 -P pager=off -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"
  ' <<'SQL'
BEGIN READ ONLY;
SET LOCAL statement_timeout = '8s';
SET LOCAL TIME ZONE 'Asia/Shanghai';

SELECT id, name, provider, primary_model, extra_models, enabled,
       interval_seconds, (endpoint ~ '^https?://(tokenpro[.]work|43[.]155[.]168[.]61)([:/]|$)') AS calls_production,
       last_checked_at
FROM channel_monitors
WHERE primary_model ILIKE 'grok%' OR extra_models::text ILIKE '%grok%'
   OR endpoint ~ '^https?://(tokenpro[.]work|43[.]155[.]168[.]61)([:/]|$)'
ORDER BY id LIMIT 20;

SELECT monitor_id, model, status, latency_ms, checked_at
FROM channel_monitor_histories
WHERE model = 'grok-4.5' AND checked_at > now() - interval '24 hours'
ORDER BY checked_at DESC LIMIT 12;

SELECT p.id, p.account_id, a.platform, p.model_id, p.cron_expression, p.enabled, p.last_run_at
FROM scheduled_test_plans AS p JOIN accounts AS a ON p.account_id = a.id
WHERE a.platform = 'grok' OR p.model_id ILIKE 'grok%'
ORDER BY p.id LIMIT 16;

SELECT created_at, duration_ms, input_tokens, output_tokens, actual_cost
FROM usage_logs
WHERE created_at > now() - interval '24 hours'
  AND user_id = 1 AND api_key_id = 433 AND model = 'grok-4.5'
  AND ip_address = '43.155.168.61'
ORDER BY created_at DESC LIMIT 12;

ROLLBACK;
SQL
done
