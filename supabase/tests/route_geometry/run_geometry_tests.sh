#!/bin/bash
# Local tests for 20261201130000_route_geometry.sql (PostgreSQL 16, disposable copy of the
# Start Route E2E DB, star road graph fixture). Never touches NEW KLSEL or OLD DEV.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
M=${MIG:-$HERE/../../migrations/20261201130000_route_geometry.sql}
RB=${RB:-$HERE/../../migrations/20261201130000_route_geometry.rollback.sql}
PRIOR=${PRIOR:-"$HERE/../../migrations/20261130100000_claim_pickup_window.sql $HERE/../../migrations/20261130110000_started_stop_source_check.sql $HERE/../../migrations/20261130120000_my_claim_references.sql"}
P="psql -h /tmp/pgfc -p 55434 -U postgres -X -q -v ON_ERROR_STOP=1"; DB=geo_run; Q="$P -d $DB -At"
fail(){ echo "FAIL $*"; exit 1; }
expect_fail(){ out=$($P -d $DB -f "$1" 2>&1) && fail "$3 unexpectedly succeeded"; grep -q "$2" <<<"$out" || fail "$3: $out"; echo "PASS $3 refused ($2)"; }
$P -d postgres -c "drop database if exists $DB" -c "create database $DB template e2e" >/dev/null 2>&1
for m in $PRIOR; do $P -d $DB -f "$m" >/dev/null; done
$Q -c "SET session_replication_role=replica; UPDATE public.claim_leases SET issued_at=clock_timestamp()-interval '10 minutes', expires_at=clock_timestamp()+interval '6 hours' WHERE lease_status='ACTIVE'" >/dev/null
$Q -c "CREATE TABLE public.base_hashes AS SELECT md5(p.prosrc) h FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname IN ('public','routing_private') AND p.proname IN ('get_my_authorized_route','get_my_route_candidate_status','store_routing_matrix','project_remaining','coord_location_allowed'); GRANT SELECT ON public.base_hashes TO PUBLIC" >/dev/null
$P -d $DB -f "$M" >/dev/null && echo "PASS M00 migration applied after the three deployed 30 Nov migrations"
$P -d $DB -f "$HERE/10_star_fixture.sql" >/dev/null
psql -h /tmp/pgfc -p 55434 -U postgres -d $DB -X -At -v ON_ERROR_STOP=1 -f "$HERE/20_geometry_tests.sql" | grep '^PASS' || fail "SQL tests"
expect_fail "$M" ROUTE_GEOMETRY_ALREADY_APPLIED "M01 second migration run"
$P -d $DB -f "$RB" >/dev/null
[ "$($Q -c "select to_regclass('routing_private.matrix_arc_paths') is null and to_regprocedure('public.store_routing_matrix_paths(uuid,jsonb)') is null and to_regprocedure('public.get_my_route_geometry(uuid)') is null and to_regprocedure('public.get_my_candidate_geometry(uuid)') is null and to_regprocedure('routing_private.geometry_leg(uuid,text,text,boolean,text,integer,uuid,uuid)') is null and to_regprocedure('routing_private.arc_path_check(integer[],text,text,text)') is null")" = t ] && echo "PASS M02 rollback removes every added object"
[ "$($Q -c "select count(*)=(select count(*) from public.base_hashes) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname in ('public','routing_private') and md5(p.prosrc) in (select h from public.base_hashes)")" = t ] && echo "PASS M03 base functions identical after rollback"
$P -d $DB -f "$M" >/dev/null && echo "PASS M04 re-apply after rollback"
$Q -c "CREATE OR REPLACE FUNCTION routing_private.coord_checkpoint(p_route uuid) RETURNS timestamptz LANGUAGE sql STABLE AS \$f\$ SELECT NULL::timestamptz \$f\$" >/dev/null
$P -d $DB -f "$RB" >/dev/null
expect_fail "$M" ROUTE_GEOMETRY_UNEXPECTED_BASE "M05 migration on a changed base"
[ "$($Q -c "select to_regclass('routing_private.matrix_arc_paths') is null")" = t ] && echo "PASS M05 nothing left behind by the refused run"
$P -d postgres -c "drop database $DB" >/dev/null
