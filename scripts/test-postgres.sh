#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."
: "${POSTGRES_TEST_IMAGE:?Set to an approved PostgreSQL 17 image by digest}"
[[ "$POSTGRES_TEST_IMAGE" =~ @sha256:[[:xdigit:]]{64}$ ]]
password=$(openssl rand -hex 24)
id=$(docker run --rm --detach --pull never -p 127.0.0.1::5432 -e POSTGRES_PASSWORD="$password" "$POSTGRES_TEST_IMAGE")
trap 'docker stop "$id" >/dev/null 2>&1 || true' EXIT
for ((i=0;i<60;i++)); do
 if docker exec "$id" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1; then break; fi
 sleep 1
done
psql() { docker exec -i "$id" psql -X -v ON_ERROR_STOP=1 -U postgres "$@"; }
printf "CREATE ROLE dbaas_api LOGIN PASSWORD '%s'; CREATE ROLE dbaas_worker LOGIN PASSWORD '%s';\n" "$password" "$password" | psql >/dev/null
psql < migrations/001_foundation.sql >/dev/null
psql < tests/fixtures/seed.sql >/dev/null
host=$(docker port "$id" 5432/tcp)
DBAAS_TEST_API_DSN="postgres://dbaas_api:$password@$host/postgres?sslmode=disable" \
DBAAS_TEST_WORKER_DSN="postgres://dbaas_worker:$password@$host/postgres?sslmode=disable" \
 go test -race -count=1 ./...
