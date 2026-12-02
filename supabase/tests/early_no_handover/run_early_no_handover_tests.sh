#!/bin/bash
# Local tests for 20261202100000_early_no_handover.sql (PostgreSQL 16, disposable copy of the
# Start Route E2E DB with every migration deployed on NEW KLSEL applied first). Never touches
# NEW KLSEL or OLD DEV.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
MIGS=${MIGS:-$HERE/../../migrations}
M=$MIGS/20261202100000_early_no_handover.sql; RB=$MIGS/20261202100000_early_no_handover.rollback.sql
DEPLOYED="20261123220000_fix_reconciliation_inbox_listing_join 20261130100000_claim_pickup_window 20261130110000_started_stop_source_check 20261130120000_my_claim_references 20261130130000_current_pickup_contact 20261130140000_household_pickup_2100 20261201100000_historical_planning_recovery 20261201110000_shared_notification_feed 20261201120000_consolidate_reconciliation_notifications 20261201130000_route_geometry"
P="psql -h /tmp/pgfc -p 55434 -U postgres -X -q -v ON_ERROR_STOP=1"; DB=ob_run; Q="$P -d $DB -At"
fail(){ echo "FAIL $*"; exit 1; }
expect_fail(){ out=$($P -d $DB -f "$1" 2>&1) && fail "$3 unexpectedly succeeded"; grep -q "$2" <<<"$out" || fail "$3: $out"; echo "PASS $3 refused ($2)"; }
$P -d postgres -c "drop database if exists $DB" -c "create database $DB template e2e" >/dev/null 2>&1
for m in $DEPLOYED; do $P -d $DB -f "$MIGS/$m.sql" >/dev/null; done
$Q -c "SET session_replication_role=replica; UPDATE public.claim_leases SET issued_at=clock_timestamp()-interval '10 minutes', expires_at=clock_timestamp()+interval '6 hours' WHERE lease_status='ACTIVE'" >/dev/null
# Fixture repair: the E2E seed inserted claims without their claim_requests rows (production
# claims always have one via claim_listing). A second UPDATE of the same claim row in one
# transaction re-checks that foreign key, so add the missing request rows (test data only).
$Q -c "SET session_replication_role=replica; INSERT INTO public.claim_requests(request_id,listing_id,ngo_user_id,request_digest,outcome,result_claim_id,completed_at) SELECT c.request_id,c.listing_id,c.ngo_user_id,md5(c.listing_id::text||':'||c.ngo_user_id::text),'SUCCESS',c.claim_id,c.claimed_at FROM public.donation_claims c WHERE NOT EXISTS(SELECT 1 FROM public.claim_requests r WHERE r.request_id=c.request_id)" >/dev/null
HASHES="SELECT md5(string_agg(p.oid::regprocedure::text||md5(prosrc),',' ORDER BY p.oid::regprocedure::text)) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname IN ('public','routing_private','resolution_private')"
BASE=$($Q -c "$HASHES")
$P -d $DB -f "$M" >/dev/null && echo "PASS M00 migration applied after every migration deployed on NEW KLSEL"
psql -h /tmp/pgfc -p 55434 -U postgres -d $DB -X -At -v ON_ERROR_STOP=1 -f "$HERE/20_early_no_handover_tests.sql" | grep '^PASS' || fail "SQL tests"
bash "$HERE/30_concurrency.sh" "$DB" || fail "concurrency"
expect_fail "$M" EARLY_NO_HANDOVER_ALREADY_APPLIED "M01 second migration run"
$P -d $DB -f "$RB" >/dev/null
[ "$($Q -c "$HASHES")" = "$BASE" ] && echo "PASS M02 rollback restores every function body exactly"
[ "$($Q -c "select count(*) from information_schema.columns where table_name='claim_reconciliation_cases' and column_name in ('origin','report_reason','reported_by','reported_at')")" = 0 ] && echo "PASS M03 rollback removes the report columns (no reported cases)"
$P -d $DB -f "$M" >/dev/null && echo "PASS M04 re-apply after rollback"
$P -d $DB -f "$RB" >/dev/null
$Q -c "CREATE OR REPLACE FUNCTION routing_private.coord_counterpart(p_claim uuid) RETURNS uuid LANGUAGE sql STABLE AS \$f\$ SELECT NULL::uuid \$f\$" >/dev/null
expect_fail "$M" EARLY_NO_HANDOVER_UNEXPECTED_BASE "M05 migration on a changed base"
[ "$($Q -c "select to_regprocedure('public.report_my_unsuccessful_pickup(uuid,text,uuid)') is null")" = t ] && echo "PASS M05 nothing left behind by the refused run"
$P -d postgres -c "drop database $DB" >/dev/null
