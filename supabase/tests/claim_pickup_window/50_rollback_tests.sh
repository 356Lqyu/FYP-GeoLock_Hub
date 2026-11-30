#!/bin/bash
set -euo pipefail
export PGHOST=/tmp/pgip PGPORT=55433 PGUSER=postgres
DB=$1; HERE=$(cd "$(dirname "$0")" && pwd); Q="psql -X -At -v ON_ERROR_STOP=1 -d $DB"
M=${MIG:-$HERE/../../migrations/20261130100000_claim_pickup_window.sql}; RB=$HERE/20261130100000_claim_pickup_window.rollback.sql
fail(){ echo "FAIL $*"; exit 1; }
expect_fail(){ if $Q -f "$1" >/dev/null 2>/tmp/rbf.txt; then fail "$3 accepted"; fi; grep -q "$2" /tmp/rbf.txt || fail "$3: $(cat /tmp/rbf.txt)"; echo "PASS $3 refused ($2)"; }
expect_fail "$M" CLAIM_PICKUP_WINDOW_ALREADY_APPLIED "R01 second migration run"
$Q -c "select test_cw.set_hours('{}')" >/dev/null
L=$($Q -c "select test_cw.make_batch()")
[ "$($Q -c "select test_cw.claim_as('a0000000-0000-4000-8000-00000000000a','$L')->>'reason_code'")" = PICKUP_WINDOW_UNAVAILABLE ] || fail R02
$Q -f "$RB" >/dev/null && echo "PASS R02 rollback applied"
[ "$($Q -c "select md5(prosrc) from pg_proc where oid='public.claim_listing(uuid,uuid)'::regprocedure")" = c8d324772b12c843fba231e7ea733914 ] || fail "R03 body"
[ "$($Q -c "select to_regprocedure('routing_private.claim_pickup_window(uuid,timestamptz)') is null")" = t ] || fail "R03 helper"
[ "$($Q -c "select proacl::text from pg_proc where oid='public.claim_listing(uuid,uuid)'::regprocedure")" = "{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}" ] || fail "R03 acl"
echo "PASS R03 rollback restores the reviewed claim_listing body (md5 c8d32477...) and its grants; helper dropped"
L2=$($Q -c "select test_cw.make_batch()")
[ "$($Q -c "select test_cw.claim_as('a0000000-0000-4000-8000-00000000000a','$L2')->>'outcome'")" = SUCCESS ] || fail R04
echo "PASS R04 after rollback a claim is accepted without the window check (previous behaviour)"
expect_fail "$RB" CLAIM_PICKUP_WINDOW_ROLLBACK_NOT_APPLIED "R05 second rollback"
$Q -f "$M" >/dev/null && echo "PASS R06 migration re-applied after rollback"
L3=$($Q -c "select test_cw.make_batch()")
[ "$($Q -c "select test_cw.claim_as('a0000000-0000-4000-8000-00000000000a','$L3')->>'reason_code'")" = PICKUP_WINDOW_UNAVAILABLE ] || fail R07
echo "PASS R07 re-applied check refuses again"
