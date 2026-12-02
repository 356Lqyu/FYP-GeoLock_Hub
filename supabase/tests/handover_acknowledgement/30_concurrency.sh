#!/bin/bash
# Real two-session races on one completed claim (disposable DB only).
#  C01 donor YES and donor NO (different requests) at the same time: exactly one statement.
#  C02 NGO maintains and withdraws at the same time: exactly one response.
#  C03 while an acknowledgement transaction is open, the claim/lease/listing/donation/task
#      rows can still be locked NOWAIT: the acknowledgement never blocks route operations.
set -uo pipefail
DB=$1; P="psql -h /tmp/pgfc -p 55434 -U postgres -X -At -d $DB"
read -r ROUTE NGO CLAIM DONOR <<<"$($P -F' ' -c "SELECT b.route_id,b.ngo_id,t.claim_id,d.donor_user_id FROM routing_private.bindings b JOIN routing_private.items i USING(route_id) JOIN public.pickup_tasks t USING(task_id) JOIN public.listings l USING(listing_id) JOIN public.donations d ON d.donation_id=l.donation_id WHERE t.task_status='DISPATCHED' AND l.source_type='DIRECT_DONATION' LIMIT 1")"
[ -n "$CLAIM" ] || { echo "no subject"; exit 1; }
T=$(mktemp -d)
SNAP="SELECT md5(concat_ws('|',(SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY donation_id)) FROM public.donations x),(SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY claim_id)) FROM public.donation_claims x),(SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY task_id)) FROM public.pickup_tasks x),(SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY route_id,task_id)) FROM routing_private.items x)))"

# Complete the pickup for real (committed; this whole DB is disposable).
$P -v ON_ERROR_STOP=1 >/dev/null <<SQL || { echo "complete failed"; exit 1; }
BEGIN; SELECT set_config('request.jwt.claim.sub','$NGO',true); SET LOCAL ROLE authenticated;
SELECT public.complete_pickup('$CLAIM',true); COMMIT;
SQL
BEFORE=$($P -c "$SNAP")

as_user(){ # user, sql, hold-seconds
 $P -v ON_ERROR_STOP=1 2>&1 <<SQL
BEGIN; SELECT set_config('request.jwt.claim.sub','$1',true); SET LOCAL ROLE authenticated;
$2; SELECT pg_sleep($3); COMMIT;
SQL
}

# C01
as_user "$DONOR" "SELECT (public.acknowledge_my_handover('$CLAIM',true,NULL,gen_random_uuid()))->>'outcome'" 2 > $T/hb_a.txt & A=$!
sleep 0.5
as_user "$DONOR" "SELECT (public.acknowledge_my_handover('$CLAIM',false,'OTHER',gen_random_uuid()))->>'outcome'" 0 > $T/hb_b.txt
wait $A
grep -q CONFIRMED $T/hb_a.txt || { echo "C01 A: $(cat $T/hb_a.txt)"; exit 1; }
grep -q HANDOVER_ACK_ALREADY_RECORDED $T/hb_b.txt || { echo "C01 B: $(cat $T/hb_b.txt)"; exit 1; }
[ "$($P -c "select count(*)||':'||bool_and(handed_over) from public.handover_acknowledgements where claim_id='$CLAIM'")" = "1:true" ] || { echo "C01 rows"; exit 1; }
echo "PASS C01 concurrent YES and NO from the donor: the first commits, the second waits then is refused HANDOVER_ACK_ALREADY_RECORDED; one statement"

# Reset to a dispute for C02 (test-only: evidence is otherwise immutable).
$P -c "SET session_replication_role=replica; DELETE FROM public.handover_acknowledgements WHERE claim_id='$CLAIM'; DELETE FROM public.audit_events WHERE claim_id='$CLAIM' AND event_type LIKE 'HANDOVER_%'" >/dev/null
as_user "$DONOR" "SELECT (public.acknowledge_my_handover('$CLAIM',false,'NGO_DID_NOT_ARRIVE',gen_random_uuid()))->>'outcome'" 0 > $T/hb_s.txt; grep -q DISPUTED $T/hb_s.txt || { echo "C02 setup: $(cat $T/hb_s.txt)"; exit 1; }
as_user "$NGO" "SELECT (public.respond_to_my_handover_dispute('$CLAIM',true,NULL,gen_random_uuid()))->>'outcome'" 2 > $T/hb_a.txt & A=$!
sleep 0.5
as_user "$NGO" "SELECT (public.respond_to_my_handover_dispute('$CLAIM',false,NULL,gen_random_uuid()))->>'outcome'" 0 > $T/hb_b.txt
wait $A
grep -q NGO_MAINTAINS $T/hb_a.txt || { echo "C02 A: $(cat $T/hb_a.txt)"; exit 1; }
grep -q HANDOVER_DISPUTE_ALREADY_ANSWERED $T/hb_b.txt || { echo "C02 B: $(cat $T/hb_b.txt)"; exit 1; }
[ "$($P -c "select ngo_collected from public.handover_acknowledgements where claim_id='$CLAIM'")" = t ] || { echo "C02 row"; exit 1; }
echo "PASS C02 concurrent NGO responses: one recorded (maintains), the other refused HANDOVER_DISPUTE_ALREADY_ANSWERED"

# C03 reset, then hold an acknowledgement open and lock every custody row of the claim NOWAIT.
$P -c "SET session_replication_role=replica; DELETE FROM public.handover_acknowledgements WHERE claim_id='$CLAIM'; DELETE FROM public.audit_events WHERE claim_id='$CLAIM' AND event_type LIKE 'HANDOVER_%'" >/dev/null
as_user "$DONOR" "SELECT (public.acknowledge_my_handover('$CLAIM',true,NULL,gen_random_uuid()))->>'outcome'" 3 > $T/hb_a.txt & A=$!
sleep 1
L=$($P -v ON_ERROR_STOP=1 2>&1 <<SQL
BEGIN;
SELECT count(*) FROM public.donation_claims WHERE claim_id='$CLAIM' FOR UPDATE NOWAIT;
SELECT count(*) FROM public.claim_leases WHERE claim_id='$CLAIM' FOR UPDATE NOWAIT;
SELECT count(*) FROM public.pickup_tasks WHERE claim_id='$CLAIM' FOR UPDATE NOWAIT;
SELECT count(*) FROM public.listings WHERE listing_id=(SELECT listing_id FROM public.donation_claims WHERE claim_id='$CLAIM') FOR UPDATE NOWAIT;
SELECT count(*) FROM public.donations WHERE donation_id=(SELECT donation_id FROM public.listings l JOIN public.donation_claims c USING(listing_id) WHERE c.claim_id='$CLAIM') FOR UPDATE NOWAIT;
SELECT count(*) FROM routing_private.items WHERE route_id='$ROUTE' FOR UPDATE NOWAIT;
SELECT count(*) FROM public.pickup_routes WHERE route_id='$ROUTE' FOR UPDATE NOWAIT;
ROLLBACK;
SQL
)
wait $A
echo "$L" | grep -qi "could not obtain lock" && { echo "C03 blocked: $L"; exit 1; }
grep -q CONFIRMED $T/hb_a.txt || { echo "C03 A: $(cat $T/hb_a.txt)"; exit 1; }
echo "PASS C03 an open acknowledgement holds no custody or route lock (claim, lease, task, listing, donation, route items, route all lockable NOWAIT)"
[ "$($P -c "$SNAP")" = "$BEFORE" ] || { echo "custody changed by races"; exit 1; }
echo "PASS C04 custody and route items unchanged after all races"
