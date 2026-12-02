#!/bin/bash
# Local tests for 20261202110000_handover_acknowledgement.sql (PostgreSQL 16). Every database
# here is a disposable copy of the Start Route E2E DB with every migration deployed on NEW KLSEL
# applied first. Never touches NEW KLSEL or OLD DEV.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
MIGS=${MIGS:-$HERE/../../migrations}
TASKA_TESTS=${TASKA_TESTS:-$HERE/../early_no_handover}
M=$MIGS/20261202110000_handover_acknowledgement.sql; RB=$MIGS/20261202110000_handover_acknowledgement.rollback.sql
A=$MIGS/20261202100000_early_no_handover.sql
DEPLOYED="20261123220000_fix_reconciliation_inbox_listing_join 20261130100000_claim_pickup_window 20261130110000_started_stop_source_check 20261130120000_my_claim_references 20261130130000_current_pickup_contact 20261130140000_household_pickup_2100 20261201100000_historical_planning_recovery 20261201110000_shared_notification_feed 20261201120000_consolidate_reconciliation_notifications 20261201130000_route_geometry"
P="psql -h /tmp/pgfc -p 55434 -U postgres -X -q -v ON_ERROR_STOP=1"
fail(){ echo "FAIL $*"; exit 1; }
HASHES="SELECT md5(string_agg(p.oid::regprocedure::text||md5(prosrc),',' ORDER BY p.oid::regprocedure::text)) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname IN ('public','routing_private','resolution_private')"

setup(){ # fresh disposable DB = E2E fixture + every NEW KLSEL migration
 local db=$1
 $P -d postgres -c "drop database if exists $db" -c "create database $db template e2e" >/dev/null 2>&1
 for m in $DEPLOYED; do $P -d $db -f "$MIGS/$m.sql" >/dev/null; done
 $P -d $db -c "SET session_replication_role=replica; UPDATE public.claim_leases SET issued_at=clock_timestamp()-interval '10 minutes', expires_at=clock_timestamp()+interval '6 hours' WHERE lease_status='ACTIVE'" >/dev/null
 # Fixture repair (test data only): the E2E seed has no donor_profiles rows (the notification
 # feed requires one for a donor, as on NEW KLSEL) and no claim_requests rows for its claims.
 $P -d $db -c "INSERT INTO public.donor_profiles(user_id) SELECT user_id FROM public.user_profiles WHERE role='DONOR' ON CONFLICT DO NOTHING" >/dev/null
 # Fixture repair (test data only): the E2E seed has no claim_requests rows for its claims.
 $P -d $db -c "SET session_replication_role=replica; INSERT INTO public.claim_requests(request_id,listing_id,ngo_user_id,request_digest,outcome,result_claim_id,completed_at) SELECT c.request_id,c.listing_id,c.ngo_user_id,md5(c.listing_id::text||':'||c.ngo_user_id::text),'SUCCESS',c.claim_id,c.claimed_at FROM public.donation_claims c WHERE NOT EXISTS(SELECT 1 FROM public.claim_requests r WHERE r.request_id=c.request_id)" >/dev/null
}
run_sql(){ psql -h /tmp/pgfc -p 55434 -U postgres -d "$1" -X -At -v ON_ERROR_STOP=1 -f "$2" | grep '^PASS' || fail "$2 on $1"; }
expect_fail(){ out=$($P -d "$1" -f "$2" 2>&1) && fail "$4 unexpectedly succeeded"; grep -q "$3" <<<"$out" || fail "$4: $out"; echo "PASS $4 refused ($3)"; }

# 1. Behaviour tests (Task B alone)
setup hb_run
$P -d hb_run -f "$M" >/dev/null && echo "PASS M00 migration applied after every migration deployed on NEW KLSEL"
# Make the fixture's DISPATCHED pickups count as completed after activation.
$P -d hb_run -c "UPDATE handover_private.config SET activated_at = clock_timestamp() - interval '1 minute'" >/dev/null
run_sql hb_run "$HERE/20_handover_ack_tests.sql"
bash "$HERE/30_concurrency.sh" hb_run || fail "concurrency"

# 2. Migration safety
setup hb_mig
BASE=$($P -d hb_mig -At -c "$HASHES")
$P -d hb_mig -f "$M" >/dev/null
expect_fail hb_mig "$M" HANDOVER_ACK_ALREADY_APPLIED "M01 second migration run"
$P -d hb_mig -f "$RB" >/dev/null
[ "$($P -d hb_mig -At -c "$HASHES")" = "$BASE" ] && echo "PASS M02 rollback restores every function body exactly (feed and hub activity included)" || fail M02
[ "$($P -d hb_mig -At -c "select to_regclass('public.handover_acknowledgements') is null and to_regnamespace('handover_private') is null")" = t ] && echo "PASS M03 rollback removes table and schema when no statement was recorded" || fail M03
$P -d hb_mig -f "$M" >/dev/null && echo "PASS M04 re-apply after rollback"
$P -d hb_mig -c "SET session_replication_role=replica; INSERT INTO public.handover_acknowledgements(claim_id,listing_id,source_type,donation_id,actor_user_id,actor_role,handed_over,request_id) SELECT c.claim_id,c.listing_id,'DIRECT_DONATION',l.donation_id,gen_random_uuid(),'DONOR',true,gen_random_uuid() FROM public.donation_claims c JOIN public.listings l USING(listing_id) WHERE c.claim_status='COMPLETED' LIMIT 1" >/dev/null
$P -d hb_mig -f "$RB" >/dev/null 2>&1
[ "$($P -d hb_mig -At -c "select count(*) from public.handover_acknowledgements")" = 1 ] && [ "$($P -d hb_mig -At -c "$HASHES")" = "$BASE" ] && echo "PASS M05 rollback with recorded evidence keeps the statements but restores every function body" || fail M05
setup hb_mig2
$P -d hb_mig2 -c "CREATE OR REPLACE FUNCTION routing_private.legacy_complete_pickup(p_claim uuid, p_handover_confirmed boolean) RETURNS void LANGUAGE sql AS \$f\$ SELECT \$f\$" >/dev/null
expect_fail hb_mig2 "$M" HANDOVER_ACK_UNEXPECTED_BASE "M06 migration on a changed base"
[ "$($P -d hb_mig2 -At -c "select to_regclass('public.handover_acknowledgements') is null")" = t ] && echo "PASS M06 nothing left behind by the refused run" || fail M06

# 3. Task A compatibility, both deployment orders
for order in AB BA; do
 db=hb_$(tr A-Z a-z <<<"$order"); setup $db
 if [ $order = AB ]; then $P -d $db -f "$A" >/dev/null; $P -d $db -f "$M" >/dev/null; else $P -d $db -f "$M" >/dev/null; $P -d $db -f "$A" >/dev/null; fi
 $P -d $db -c "UPDATE handover_private.config SET activated_at = clock_timestamp() - interval '1 minute'" >/dev/null
 n=$(run_sql $db "$TASKA_TESTS/20_early_no_handover_tests.sql" | wc -l)
 echo "PASS X00-$order Task A suite passes with both migrations applied (order $order): $n Task A tests"
 run_sql $db "$HERE/40_task_a_compat.sql" | sed "s/^PASS X/PASS [$order] X/"
done

for db in hb_run hb_mig hb_mig2 hb_ab hb_ba; do $P -d postgres -c "drop database $db" >/dev/null; done
