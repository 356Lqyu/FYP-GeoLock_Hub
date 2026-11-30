#!/bin/bash
# Disposable local DB: consolidated install (PG16 harness variant) + stubs + migration + fixtures.
set -euo pipefail
export PGHOST=/tmp/pgip PGPORT=55433 PGUSER=postgres
DB=$1; MIGRATE=${2:-yes}; HERE=$(cd "$(dirname "$0")" && pwd)
psql -qd postgres -c "drop database if exists $DB" -c "create database $DB template cw_base" >/dev/null
[ "$MIGRATE" = yes ] && psql -X -q -v ON_ERROR_STOP=1 -d $DB -f "${MIG:-$HERE/../../migrations/20261130100000_claim_pickup_window.sql}" >/dev/null
psql -X -q -v ON_ERROR_STOP=1 -d $DB -f "$HERE/10_fixtures.sql" >/dev/null
echo "built $DB (migration=$MIGRATE)"
