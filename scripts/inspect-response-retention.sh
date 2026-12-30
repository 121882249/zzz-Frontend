#!/usr/bin/env bash
set -euo pipefail
hour="${1:?}"
fingerprints="${2:?}"
item="${3:?}"
begin="$(date -u -d "${hour/T/ }":00:00 +%FT%TZ)"
end="$(date -u -d "$begin + 1 hour" +%FT%TZ)"
docker exec -i sub2api-postgres sh -ceu '
  export PGPASSWORD=${POSTGRES_PASSWORD:-}
  export PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=10000"
  exec psql -X -qAt -v ON_ERROR_STOP=1 -v start="$1" -v stop="$2" -v fingerprints="$3" -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"
' sh "$begin" "$end" "$fingerprints" <<'SQL'
SELECT 'usage_matches=' || count(*) || ' upstream_request_id_present=' ||
       count(*) FILTER (WHERE nullif(upstream_request_id, '') IS NOT NULL)
FROM usage_logs
WHERE created_at >= :'start'::timestamptz AND created_at < :'stop'::timestamptz
  AND (md5(regexp_replace(request_id, '^(client|local):', '')) = ANY(string_to_array(:'fingerprints', ',')) OR
       md5(upstream_request_id) = ANY(string_to_array(:'fingerprints', ',')));
SELECT 'ops_error_matches=' || count(*) || ' with_upstream_details=' ||
       count(*) FILTER (WHERE upstream_errors IS NOT NULL OR nullif(upstream_error_detail, '') IS NOT NULL)
FROM ops_error_logs
WHERE created_at >= :'start'::timestamptz AND created_at < :'stop'::timestamptz
  AND (md5(request_id) = ANY(string_to_array(:'fingerprints', ',')) OR
       md5(client_request_id) = ANY(string_to_array(:'fingerprints', ',')));
SELECT 'ops_system_matches=' || count(*) || ' with_response_body_field=' ||
       count(*) FILTER (WHERE extra::text LIKE '%upstream_response_body%')
FROM ops_system_logs
WHERE created_at >= :'start'::timestamptz AND created_at < :'stop'::timestamptz
  AND (md5(request_id) = ANY(string_to_array(:'fingerprints', ',')) OR
       md5(client_request_id) = ANY(string_to_array(:'fingerprints', ',')));
SQL
summarize() {
  python3 -c '
import hashlib
import re
import sys

requests = set(sys.argv[1].split(","))
item = sys.argv[2]
lines = matches = item_matches = bodies = 0
for line in sys.stdin:
    lines += 1
    ids = re.findall(r"\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b", line)
    if any(hashlib.md5(value.encode()).hexdigest() in requests for value in ids):
        matches += 1
        if "upstream_response_body" in line or "encrypted_content" in line:
            bodies += 1
    ids = re.findall(r"\brs_[a-zA-Z0-9_-]+\b", line)
    if any(hashlib.md5(value.encode()).hexdigest() == item for value in ids):
        item_matches += 1
print(f"{sys.argv[3]}_log_lines={lines} request_matches={matches} response_body_markers={bodies} item_id_matches={item_matches}")
' "$fingerprints" "$item" "$1"
}
docker logs --since "$begin" --until "$end" sub2api 2>&1 | summarize container
next_hour="$(date -u -d "$begin + 8 hours" +%Y-%m-%dT%H)"
docker exec sub2api sh -ceu '
  file=${LOG_OUTPUT_FILE_PATH:-${DATA_DIR:-/app/data}/logs/sub2api.log}
  for log in "$file" "${file%.log}"-*.log "${file%.log}"-*.log.gz; do
    [ -f "$log" ] || continue
    case "$log" in
      *.gz) gzip -dc "$log" ;;
      *) cat "$log" ;;
    esac
  done
' sh | awk -v utc="$hour" -v local_hour="$next_hour" 'index(substr($0,1,100),utc) || index(substr($0,1,100),local_hour)' | summarize app_file
