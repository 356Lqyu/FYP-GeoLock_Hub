#!/bin/bash
# Rollback / re-apply / guard tests on a fresh disposable copy of the local E2E DB.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
M=${MIG:-$HERE/../../migrations/20261130110000_started_stop_source_check.sql}; RB=$HERE/20261130110000_started_stop_source_check.rollback.sql
P="psql -h /tmp/pgfc -p 55434 -U postgres -X -q -v ON_ERROR_STOP=1"; DB=ss_r; Q="$P -d $DB -At"
fail(){ echo "FAIL $*"; exit 1; }
expect_fail(){ out=$($P -d $DB -f "$1" 2>&1) && fail "$3 unexpectedly succeeded"; grep -q "$2" <<<"$out" || fail "$3: $out"; echo "PASS $3 refused ($2)"; }
md5(){ $Q -c "select md5(replace(prosrc,chr(13),'')) from pg_proc where oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure"; }
stale_count(){ $Q -c "select count(*) from routing_private.items i join routing_private.bindings b using(route_id) cross join lateral jsonb_array_elements(routing_private.project_remaining(i.route_id,b.started_at+interval '10 minutes')->'stops') p where p->>'task_id'=i.task_id::text and p->>'reason'='SOURCE_STALE'"; }
$P -d postgres -c "drop database if exists $DB" -c "create database $DB template e2e" >/dev/null
[ "$(md5)" = dd7acd39ccf76a08136b47f765813497 ] || fail "R00 base"
B=$(stale_count); [ "$B" -ge 4 ] || fail "R00 before=$B"; echo "PASS R00 unfixed copy reproduces the warning: $B dispatched stops SOURCE_STALE"
expect_fail "$RB" STARTED_STOP_SOURCE_CHECK_ROLLBACK_NOT_APPLIED "R01 rollback before migration"
$P -d $DB -f "$M" >/dev/null; [ "$(md5)" = f9e860af1f94d09a3e3c3b958b7639eb ] && [ "$(stale_count)" = 0 ] || fail R02; echo "PASS R02 migration applied: 0 SOURCE_STALE"
expect_fail "$M" STARTED_STOP_SOURCE_CHECK_ALREADY_APPLIED "R03 second migration run"
$P -d $DB -f "$RB" >/dev/null
[ "$(md5)" = dd7acd39ccf76a08136b47f765813497 ] || fail "R04 md5"
[ "$($Q -c "select to_regprocedure('routing_private.dispatched_observation(jsonb,jsonb)') is null and to_regprocedure('routing_private.dispatch_untouched(jsonb,xid8)') is null")" = t ] || fail "R04 helper"
[ "$($Q -c "select proacl::text from pg_proc where oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure")" = "{postgres=X/postgres}" ] || fail "R04 acl"
[ "$(stale_count)" = "$B" ] || fail "R04 behaviour"; echo "PASS R04 rollback restores the reviewed body (md5 dd7acd39...), ACL, drops both helpers, and the old behaviour returns ($B stale)"
expect_fail "$RB" STARTED_STOP_SOURCE_CHECK_ROLLBACK_NOT_APPLIED "R05 second rollback"
$P -d $DB -f "$M" >/dev/null && [ "$(stale_count)" = 0 ] || fail R06; echo "PASS R06 migration re-applied after rollback"
$P -d $DB -f "$RB" >/dev/null
$Q -c "CREATE OR REPLACE FUNCTION routing_private.snapshot_task(p_body jsonb,p_task uuid) RETURNS jsonb LANGUAGE sql IMMUTABLE AS \$f\$ SELECT o FROM jsonb_array_elements(p_body->'observations') o WHERE o->'task'->>'task_id'=p_task::text LIMIT 1 \$f\$" >/dev/null
expect_fail "$M" STARTED_STOP_SOURCE_CHECK_UNEXPECTED_BASE "R07 migration on a changed base"
[ "$($Q -c "select to_regprocedure('routing_private.dispatched_observation(jsonb,jsonb)') is null and to_regprocedure('routing_private.dispatch_untouched(jsonb,xid8)') is null")" = t ] || fail "R07 partial"; echo "PASS R07 nothing left behind by the refused run"
$Q -c "CREATE OR REPLACE FUNCTION routing_private.snapshot_task(p_body jsonb,p_task uuid) RETURNS jsonb LANGUAGE sql IMMUTABLE SET search_path TO 'pg_catalog', 'pg_temp' SET \"TimeZone\" TO 'UTC' SET extra_float_digits TO '0' AS \$f\$ SELECT o FROM jsonb_array_elements(p_body->'observations') o WHERE o->'task'->>'task_id'=p_task::text \$f\$" >/dev/null
[ "$($Q -c "select md5(replace(prosrc,chr(13),'')) from pg_proc where oid='routing_private.snapshot_task(jsonb,uuid)'::regprocedure")" = 61704ef635b841fe02fff0118a196aef ] || fail "R08 restore snapshot_task"
$Q -c "ALTER TABLE routing_private.items ALTER COLUMN dispatch_xid TYPE text USING dispatch_xid::text" >/dev/null
expect_fail "$M" "dispatch_xid is not xid8" "R08 migration when items.dispatch_xid is not xid8"
$P -d postgres -c "drop database $DB" >/dev/null
