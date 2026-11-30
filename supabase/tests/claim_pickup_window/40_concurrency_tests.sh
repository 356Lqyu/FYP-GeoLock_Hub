#!/bin/bash
# Real concurrent sessions against a rebuilt local DB. Prints PASS lines; exits 1 on failure.
set -euo pipefail
export PGHOST=/tmp/pgip PGPORT=55433 PGUSER=postgres
DB=$1; Q="psql -X -At -v ON_ERROR_STOP=1 -d $DB"
A=a0000000-0000-4000-8000-00000000000a; B=b0000000-0000-4000-8000-00000000000b
fail(){ echo "FAIL $*"; exit 1; }
ms(){ date +%s%3N; }

# C01: two NGOs claim the same open hub listing; A holds its transaction for 2 s.
$Q -c "select test_cw.set_hours(test_cw.always_open())" >/dev/null
L=$($Q -c "select test_cw.make_batch()")
( $Q -c "begin" -c "select test_cw.claim_as('$A','$L')->>'outcome'" -c "select pg_sleep(2)" -c "commit" > /tmp/c01a.txt ) &
sleep 0.5; t0=$(ms); RB=$($Q -c "select (test_cw.claim_as('$B','$L'))->>'reason_code'"); t1=$(ms); wait
RA=$(grep -E '^(SUCCESS|CONFLICT|INELIGIBLE)' /tmp/c01a.txt | head -1)
[ "$RA" = SUCCESS ] && [ "$RB" = CLAIM_CONFLICT ] || fail "C01 A=$RA B=$RB"
[ $((t1-t0)) -ge 1000 ] || fail "C01 B did not wait ($((t1-t0)) ms)"
[ "$($Q -c "select count(*) from public.donation_claims where listing_id='$L'")" = 1 ] || fail "C01 claim count"
echo "PASS C01 concurrent claims on one listing: A SUCCESS, B waited $((t1-t0)) ms then CONFLICT/CLAIM_CONFLICT; one claim row"

# C02: 10 listings, both NGOs fire at once for each; exactly one winner per listing.
for i in $(seq 1 10); do
  L=$($Q -c "select test_cw.make_batch()")
  $Q -c "select test_cw.claim_as('$A','$L')->>'outcome'" > /tmp/c02a_$i.txt &
  $Q -c "select test_cw.claim_as('$B','$L')->>'outcome'" > /tmp/c02b_$i.txt &
  wait
  W=$(cat /tmp/c02a_$i.txt /tmp/c02b_$i.txt | grep -c SUCCESS || true)
  [ "$W" = 1 ] || fail "C02 listing $i winners=$W"
  [ "$($Q -c "select count(*) from public.donation_claims where listing_id='$L'")" = 1 ] || fail "C02 claim rows $i"
done
echo "PASS C02 10 listings x 2 simultaneous NGOs: exactly one SUCCESS and one claim row each"

# C03: hub hours update in flight (closes the hub); a claim waits for it and uses the new hours.
L=$($Q -c "select test_cw.make_batch()")
( $Q -c "begin" -c "select test_cw.set_rules_as_admin(test_cw.closed_during_lease()) is not null" -c "select pg_sleep(2)" -c "commit" >/dev/null ) &
sleep 0.5; t0=$(ms); R=$($Q -c "select (test_cw.claim_as('$A','$L'))->>'reason_code'"); t1=$(ms); wait
[ "$R" = PICKUP_WINDOW_UNAVAILABLE ] || fail "C03 got $R"
[ $((t1-t0)) -ge 1000 ] || fail "C03 claim did not wait ($((t1-t0)) ms)"
echo "PASS C03 claim during an uncommitted hours update waited $((t1-t0)) ms and used the committed (closed) hours: refused"

# C04: the reverse; the update opens the hub, the waiting claim succeeds.
( $Q -c "begin" -c "select test_cw.set_rules_as_admin(test_cw.always_open()) is not null" -c "select pg_sleep(2)" -c "commit" >/dev/null ) &
sleep 0.5; t0=$(ms); R=$($Q -c "select (test_cw.claim_as('$A','$L'))->>'outcome'"); t1=$(ms); wait
[ "$R" = SUCCESS ] && [ $((t1-t0)) -ge 1000 ] || fail "C04 got $R after $((t1-t0)) ms"
echo "PASS C04 claim during an uncommitted update that opens the hub waited $((t1-t0)) ms and succeeded"

# C05: an hours update while a claim transaction is open waits for the claim; no deadlock.
L=$($Q -c "select test_cw.make_batch()")
( $Q -c "begin" -c "select test_cw.claim_as('$B','$L')->>'outcome'" -c "select pg_sleep(2)" -c "commit" > /tmp/c05.txt ) &
sleep 0.5; t0=$(ms); $Q -c "select test_cw.set_rules_as_admin(test_cw.always_open()) is not null" >/dev/null; t1=$(ms); wait
grep -q SUCCESS /tmp/c05.txt || fail "C05 claim $(cat /tmp/c05.txt)"
[ $((t1-t0)) -ge 1000 ] || fail "C05 update did not wait ($((t1-t0)) ms)"
echo "PASS C05 hours update during an open claim waited $((t1-t0)) ms for the claim to commit (no deadlock)"

# C06: concurrent claims on two different batches of the same hub do not block each other.
L1=$($Q -c "select test_cw.make_batch()"); L2=$($Q -c "select test_cw.make_batch()")
( $Q -c "begin" -c "select test_cw.claim_as('$A','$L1')->>'outcome'" -c "select pg_sleep(2)" -c "commit" > /tmp/c06.txt ) &
sleep 0.5; t0=$(ms); R=$($Q -c "select (test_cw.claim_as('$B','$L2'))->>'outcome'"); t1=$(ms); wait
[ "$R" = SUCCESS ] && grep -q SUCCESS /tmp/c06.txt && [ $((t1-t0)) -lt 1000 ] || fail "C06 $R $((t1-t0)) ms"
echo "PASS C06 claims on two batches of one hub ran in parallel (second took $((t1-t0)) ms): FOR SHARE locks are compatible"
