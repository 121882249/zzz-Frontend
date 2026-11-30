#!/usr/bin/env bash
set -euo pipefail

stage_app=pr7stage-app-1
stage_db=pr7stage-postgres-1
production_app=sub2api

project() {
  docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$1"
}
started_at() {
  docker inspect --format '{{.State.StartedAt}}' "$1"
}
stage_sql() {
  docker exec -i "$stage_db" sh -ceu '
    export PGPASSWORD=${POSTGRES_PASSWORD:-}
    exec psql -X -qAt -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"
  '
}

[[ "$(project "$stage_app")" == pr7stage && "$(project "$stage_db")" == pr7stage ]]
[[ "$(project "$production_app")" == sub2api-deploy ]]
production_started="$(started_at "$production_app")"

stage_sql <<'SQL'
BEGIN;
SET LOCAL statement_timeout = '8s';
DO $disable$
DECLARE
  target channel_monitors%ROWTYPE;
BEGIN
  SELECT * INTO STRICT target FROM channel_monitors WHERE id = 41 FOR UPDATE;
  IF target.name <> 'Grok Heavy' OR target.provider <> 'grok'
     OR target.primary_model <> 'grok-4.5'
     OR target.endpoint !~ '^https?://(tokenpro[.]work|43[.]155[.]168[.]61)([:/]|$)' THEN
    RAISE EXCEPTION 'Staging monitor 41 does not match the identified Grok probe';
  END IF;
  UPDATE channel_monitors SET enabled = false, updated_at = now()
    WHERE id = target.id AND enabled;
END
$disable$;
COMMIT;
SQL

stage_before="$(started_at "$stage_app")"
docker restart --time 20 "$stage_app"
stage_after="$(started_at "$stage_app")"
[[ "$stage_after" != "$stage_before" ]]

for attempt in $(seq 1 36); do
  if [[ "$(docker inspect --format '{{.State.Health.Status}}' "$stage_app")" == healthy ]]; then
    break
  fi
  sleep 3
done
[[ "$(docker inspect --format '{{.State.Health.Status}}' "$stage_app")" == healthy ]]
curl --noproxy '*' --fail --silent --show-error --max-time 8 http://127.0.0.1:18080/health |
  python3 -c 'import json,sys; assert json.load(sys.stdin)["status"] == "ok"'

verified="$(stage_sql <<'SQL'
BEGIN READ ONLY;
SELECT concat_ws('|', id, name, enabled::text)
FROM channel_monitors WHERE id = 41 AND enabled IS FALSE;
COMMIT;
SQL
)"
[[ "$verified" == '41|Grok Heavy|false' ]]
scheduler="$(docker logs --since "$stage_after" "$stage_app" 2>&1 |
  awk '/channel_monitor: runner started/ {line=$0} END {print line}')"
[[ -n "$scheduler" ]]
printf '%s\n' "$scheduler"
[[ "$(started_at "$production_app")" == "$production_started" ]]
printf 'Verified %s. Staging is healthy and its scheduler was reloaded. Production container did not restart.\n' "$verified"
