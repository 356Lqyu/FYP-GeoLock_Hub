#!/bin/bash
# Local tests for 20261130130000_current_pickup_contact.sql (PostgreSQL 16, disposable copy
# of the Start Route E2E DB). Active leases on the copy are extended to now + 6 h so the
# fixture stays inside its claim period whenever the tests run.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
M=${MIG:-$HERE/../../migrations/20261130130000_current_pickup_contact.sql}
PRIOR=${PRIOR:-"$HERE/../../migrations/20261130100000_claim_pickup_window.sql $HERE/../../migrations/20261130110000_started_stop_source_check.sql $HERE/../../migrations/20261130120000_my_claim_references.sql"}
P="psql -h /tmp/pgfc -p 55434 -U postgres -X -q -v ON_ERROR_STOP=1"; DB=pc_run; Q="$P -d $DB -At"
fail(){ echo "FAIL $*"; exit 1; }
expect_fail(){ out=$($P -d $DB -f "$1" 2>&1) && fail "$3 unexpectedly succeeded"; grep -q "$2" <<<"$out" || fail "$3: $out"; echo "PASS $3 refused ($2)"; }
$P -d postgres -c "drop database if exists $DB" -c "create database $DB template e2e" >/dev/null 2>&1
for m in $PRIOR; do $P -d $DB -f "$m" >/dev/null; done
$Q -c "SET session_replication_role=replica; UPDATE public.claim_leases SET issued_at=clock_timestamp()-interval '10 minutes', expires_at=clock_timestamp()+interval '6 hours' WHERE lease_status='ACTIVE'" >/dev/null
$P -d $DB -f "$M" >/dev/null && echo "PASS M00 migration applied after the three deployed 30 Nov migrations"
psql -h /tmp/pgfc -p 55434 -U postgres -d $DB -X -At -f "$HERE/20_contact_tests.sql" | grep '^PASS' || fail "SQL tests"
expect_fail "$M" CURRENT_PICKUP_CONTACT_ALREADY_APPLIED "M01 second migration run"
$Q -c "DROP FUNCTION public.get_my_current_pickup_contact(uuid,uuid)" >/dev/null
[ "$($Q -c "select to_regprocedure('public.get_my_current_pickup_contact(uuid,uuid)') is null")" = t ] && echo "PASS M02 rollback (DROP FUNCTION) leaves nothing behind"
$Q -c "CREATE OR REPLACE FUNCTION routing_private.is_detached(p_route uuid,p_task uuid) RETURNS boolean LANGUAGE sql STABLE AS \$f\$ SELECT false \$f\$" >/dev/null
expect_fail "$M" CURRENT_PICKUP_CONTACT_UNEXPECTED_BASE "M03 migration on a changed base"
[ "$($Q -c "select to_regprocedure('public.get_my_current_pickup_contact(uuid,uuid)') is null")" = t ] && echo "PASS M03 nothing left behind by the refused run"
$P -d postgres -c "drop database $DB" >/dev/null
