#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."
# Never connect to an externally supplied metadata DB or Docker daemon.
set +x
umask 077
: "${POSTGRES_TEST_IMAGE:?Set to an approved, cached PostgreSQL 17 image by digest}"
[[ "$POSTGRES_TEST_IMAGE" =~ @sha256:[a-f0-9]{64}$ ]]
[[ -z ${DOCKER_HOST:-} && $(docker context inspect --format '{{.Endpoints.docker.Host}}' "$(docker context show)") == unix://* ]] || { printf '%s\n' 'Requires a local Docker socket' >&2; exit 1; }
[[ $# -eq 0 || ( $# -eq 1 && ${1:-} == --schema-only ) ]] || { printf '%s\n' 'Usage: test-postgres.sh [--schema-only]' >&2; exit 2; }
shopt -s nullglob
migrations=(migrations/002_*.sql)
[[ ${#migrations[@]} -eq 1 ]] || { printf '%s\n' 'Expected exactly one WP2 forward migration' >&2; exit 1; }
# A private parent guards the Unix socket, including during initdb.
work=$(mktemp -d "${TMPDIR:-/tmp}/wp2pg.XXXXXXXX")
socket=$work/socket
id=''
cleanup() {
  if [[ -n $id ]]; then docker stop "$id" >/dev/null || return 1; fi
  if [[ -d $socket ]]; then rmdir -- "$socket" || return 1; fi
  rm -f -- "$work/fixture-domains.sql"
  rmdir -- "$work"
}
trap 'rc=$?; cleanup || rc=1; exit "$rc"' EXIT
[[ "$socket" =~ ^/[a-zA-Z0-9/_.-]+$ && ${#socket} -lt 90 ]] || { printf '%s\n' 'Choose a short local TMPDIR without special characters' >&2; exit 1; }
mkdir "$socket"
id=$(docker run --rm -d --pull never --network none --tmpfs /var/lib/postgresql/data:rw,nosuid,nodev,size=256m --mount "type=bind,src=$socket,dst=/var/run/postgresql" -e POSTGRES_HOST_AUTH_METHOD=trust "$POSTGRES_TEST_IMAGE" -c listen_addresses='')
for ((i=0;i<60;i++)); do
  # Entrypoint starts a temporary server first; wait for the final postgres PID 1.
  if docker exec "$id" sh -c 'test "$(cat /proc/1/comm)" = postgres && pg_isready -q -U postgres'; then break; fi
  if ((i == 59)); then printf '%s\n' 'Disposable PostgreSQL did not become ready' >&2; exit 1; fi
  sleep 1
done
psql_test() { docker exec -i "$id" psql -X -v ON_ERROR_STOP=1 -U postgres "$@"; }
[[ $(psql_test -Atqc 'SHOW server_version_num') == 17???? ]]
psql_test -c 'CREATE ROLE dbaas_api LOGIN' -c 'CREATE ROLE dbaas_worker LOGIN' \
  -c 'CREATE ROLE dbaas_catalog_importer LOGIN' -c 'CREATE ROLE dbaas_backup_writer NOLOGIN' \
  -c 'CREATE ROLE dbaas_restore_operator NOLOGIN' -c 'CREATE DATABASE wp2_fresh' -c 'CREATE DATABASE wp2_upgrade' >/dev/null
for db in wp2_fresh wp2_upgrade; do
  psql_test -d "$db" < migrations/001_foundation.sql >/dev/null
  if [[ $db != wp2_fresh ]]; then psql_test -d "$db" < tests/fixtures/seed.sql >/dev/null; fi
  if [[ $db == wp2_upgrade ]]; then psql_test -d "$db" < tests/fixtures/legacy-instances.sql >/dev/null; fi
  # The data owner supplies explicit domain mappings; psql temp table and 002 share a session.
  if [[ $db == wp2_fresh ]]; then
    psql_test -d "$db" < "${migrations[0]}" >/dev/null
  else
    { printf '%s\n' 'CREATE TEMP TABLE wp2_domain_map(tenant_id uuid PRIMARY KEY, domain_id uuid NOT NULL, domain_name text NOT NULL);' \
        "INSERT INTO wp2_domain_map SELECT id,'71000000-0000-4000-8000-000000000001'::uuid,'fixture-domain' FROM dbaas.tenants;"; \
      :; } > "$work/fixture-domains.sql"
    { command cat "$work/fixture-domains.sql" "${migrations[0]}"; } | psql_test -d "$db" >/dev/null
  fi
  if [[ $db == wp2_upgrade ]]; then
    psql_test -d "$db" < tests/fixtures/verify-legacy.sql >/dev/null
    psql_test -d "$db" < tests/fixtures/placement-contract.sql >/dev/null
    # Preserve both legacy slots and add one free slot for the same race test as a fresh install.
    psql_test -d "$db" -c 'UPDATE dbaas.tenants SET instance_limit=reserved+1' -c 'UPDATE dbaas.projects SET instance_limit=reserved+1' >/dev/null
  else
    psql_test -d "$db" -v wp2_seed=true < tests/fixtures/seed.sql >/dev/null
  fi
  psql_test -d "$db" < migrations/003_catalog_access.sql >/dev/null
  psql_test -d "$db" < migrations/004_supervised_recovery.sql >/dev/null
  psql_test -d "$db" < migrations/005_catalog_revisions.sql >/dev/null
  if [[ $db == wp2_fresh ]]; then
    # Optional local catalog artifact for the disposable fresh-install matrix only.
    spec='{"x-dbaas-tls":"instance-v1","componentSpecs":[{"name":"postgresql"}]}'
    if [[ -n ${DBAAS_FIXTURE_SPEC_FILE:-} ]]; then spec=$(<"$DBAAS_FIXTURE_SPEC_FILE"); fi
    psql_test -d "$db" -v domain_id=71000000-0000-4000-8000-000000000004 -v domain_name=fixture-d4 \
      -v tenant_id=30000000-0000-4000-8000-000000000004 -v cluster_id=20000000-0000-4000-8000-000000000004 -v region=fixture \
      -v project_id=10000000-0000-4000-8000-000000000004 -v project_namespace=fixture-4 -v issuer=https://fixture.invalid -v subject=member \
      -v worker_login=dbaas_worker -v admin_issuer=https://fixture.invalid -v admin_subject=admin -v admin_client_id=admin-ui \
      -v "offering_spec=$spec" < scripts/talos-dev-register.sql >/dev/null
    psql_test -d "$db" < tests/fixtures/catalog-published.sql >/dev/null
  fi
  psql_test -d "$db" < tests/fixtures/http-project.sql >/dev/null
  psql_test -d "$db" < migrations/006_commercial_packages.sql >/dev/null
  [[ $(psql_test -d "$db" -Atqc "SELECT count(*)=0 FROM dbaas.package_versions") == t ]]
  for migration in migrations/*.sql; do
    if [[ "$migration" > migrations/006_commercial_packages.sql ]]; then
      if [[ $db == wp2_upgrade && "$migration" == migrations/009_* ]]; then
        psql_test -d "$db" -v wp2_keep_connection_fixture=1 < tests/fixtures/connection-contract.sql >/dev/null
      fi
      psql_test -d "$db" < "$migration" >/dev/null
    fi
  done
  if [[ $db == wp2_upgrade ]]; then
    psql_test -d "$db" < tests/fixtures/verify-legacy.sql >/dev/null
    psql_test -d "$db" < tests/fixtures/connection-proof-upgrade.sql >/dev/null
  fi
done
printf '%s\n' 'Schema: all migrations checked on fresh and populated upgrade databases on PostgreSQL 17'
if [[ ${1:-} == --schema-only ]]; then exit 0; fi
# Synthetic OS-local identities; no site connection, passwords or TCP listeners.
for db in wp2_fresh wp2_upgrade; do
  printf 'MATRIX %s\n' "$db"
  DBAAS_TEST_VARIANT="$db" \
  DBAAS_TEST_API_DSN="postgres:///$db?host=$socket&user=dbaas_api&sslmode=disable" \
  DBAAS_TEST_WORKER_DSN="postgres:///$db?host=$socket&user=dbaas_worker&sslmode=disable" \
    go test -v -race -count=1 ./...
  [[ $(psql_test -d "$db" -Atqc "SELECT count(*) FROM dbaas.access_audit WHERE action='enable_offering' AND resource='http-pg@1' AND subject='admin'") == 1 ]]
done
