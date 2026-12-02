#!/bin/bash
# Two real sessions race on the same dispatched claim. Session A reports and holds its
# transaction open; B (complete_pickup, or a second report with another request) must wait
# on the managed route lock and then be refused, never double-apply.
set -uo pipefail
DB=$1; P="psql -h /tmp/pgfc -p 55434 -U postgres -X -At -d $DB"
read -r ROUTE NGO CLAIM <<<"$($P -F' ' -c "SELECT b.route_id,b.ngo_id,t.claim_id FROM routing_private.bindings b JOIN routing_private.items i USING(route_id) JOIN public.pickup_tasks t USING(task_id) JOIN public.listings l USING(listing_id) WHERE t.task_status='DISPATCHED' AND l.source_type='DIRECT_DONATION' LIMIT 1")"

# Real commit race: A commits after holding; B waits and must then be refused.
cat > /tmp/ob_race.sql <<SQL
BEGIN;
SELECT set_config('request.jwt.claim.sub','$NGO',true);
SET LOCAL ROLE authenticated;
SELECT (public.report_my_unsuccessful_pickup('$CLAIM','SOURCE_UNAVAILABLE','00000000-0000-4000-8000-00000000c0c0'))->>'outcome';
SELECT pg_sleep(3);
COMMIT;
SQL
for second in "SELECT public.complete_pickup('$CLAIM',true)::text" "SELECT (public.report_my_unsuccessful_pickup('$CLAIM','OTHER',gen_random_uuid()))->>'outcome'"; do
 $P -c "SET session_replication_role=replica; DELETE FROM public.claim_reconciliation_evidence WHERE case_id IN (SELECT case_id FROM public.claim_reconciliation_cases WHERE claim_id='$CLAIM'); DELETE FROM public.claim_reconciliation_cases WHERE claim_id='$CLAIM'; UPDATE public.donation_claims SET claim_status='ACTIVE' WHERE claim_id='$CLAIM'; UPDATE public.claim_leases SET lease_status='ACTIVE' WHERE claim_id='$CLAIM'; DELETE FROM resolution_private.requests WHERE request_id='00000000-0000-4000-8000-00000000c0c0'" >/dev/null
 $P -v ON_ERROR_STOP=1 -f /tmp/ob_race.sql > /tmp/ob_a.txt 2>&1 & A=$!
 sleep 1
 start=$(date +%s.%N)
 B=$($P -v ON_ERROR_STOP=1 <<SQL 2>&1
BEGIN;
SELECT set_config('request.jwt.claim.sub','$NGO',true);
SET LOCAL ROLE authenticated;
$second;
COMMIT;
SQL
)
 waited=$(python3 -c "print(round($(date +%s.%N)-$start,1))")
 wait $A
 grep -q REPORTED /tmp/ob_a.txt || { echo "A failed: $(cat /tmp/ob_a.txt)"; exit 1; }
 echo "$B" | grep -q "NOT_ACTIVE_CLAIM_HOLDER\|ACTIVE_CLAIM_REQUIRED" || { echo "B not refused: $B"; exit 1; }
 [ "$($P -c "select count(*) from public.claim_reconciliation_evidence e join public.claim_reconciliation_cases c using(case_id) where c.claim_id='$CLAIM'")" = 1 ] || { echo "duplicate evidence"; exit 1; }
 [ "$($P -c "select task_status from public.pickup_tasks where claim_id='$CLAIM'")" = DISPATCHED ] || { echo "task changed"; exit 1; }
 echo "PASS C0x concurrent '${second:7:40}...' waited ${waited}s on the route lock, then refused: $(echo "$B" | grep -o 'NOT_ACTIVE_CLAIM_HOLDER\|ACTIVE_CLAIM_REQUIRED')"
done
$P -c "SET session_replication_role=replica; DELETE FROM public.claim_reconciliation_evidence WHERE case_id IN (SELECT case_id FROM public.claim_reconciliation_cases WHERE claim_id='$CLAIM'); DELETE FROM public.claim_reconciliation_cases WHERE claim_id='$CLAIM'; UPDATE public.donation_claims SET claim_status='ACTIVE' WHERE claim_id='$CLAIM'; UPDATE public.claim_leases SET lease_status='ACTIVE' WHERE claim_id='$CLAIM'; DELETE FROM resolution_private.requests WHERE request_id='00000000-0000-4000-8000-00000000c0c0'; DELETE FROM public.audit_events WHERE claim_id='$CLAIM' AND event_type IN ('REPORT_UNSUCCESSFUL_PICKUP','CLAIM_RECONCILIATION_EVIDENCE')" >/dev/null
