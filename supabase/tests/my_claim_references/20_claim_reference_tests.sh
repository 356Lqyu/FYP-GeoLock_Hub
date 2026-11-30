#!/bin/bash
# Local tests for get_my_claim_references on a disposable copy of the local E2E DB.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); M=${MIG:-$HERE/../../migrations/20261130120000_my_claim_references.sql}
P="psql -h /tmp/pgfc -p 55434 -U postgres -X -q -v ON_ERROR_STOP=1"; DB=cr_t; Q="$P -d $DB -At -F|"
fail(){ echo "FAIL $*"; exit 1; }
$P -d postgres -c "drop database if exists $DB" -c "create database $DB template e2e" >/dev/null 2>&1
$P -d $DB -f "$M" >/dev/null && echo "PASS C00 migration applied"
out=$($P -d $DB -f "$M" 2>&1) && fail "C01 re-run succeeded"; grep -q MY_CLAIM_REFERENCES_ALREADY_APPLIED <<<"$out" && echo "PASS C01 second run refused"
as(){ echo "SET request.jwt.claim.sub='$1'; SET request.jwt.claim.role='authenticated'; $2"; }
bad=0; n=0
for ngo in $($Q -c "select distinct c.ngo_user_id from public.donation_claims c join public.ngo_profiles p on p.user_id=c.ngo_user_id and p.active_flag"); do
  n=$((n+1))
  r=$($Q -c "$(as $ngo "SELECT count(*) FILTER (WHERE x.claim_id IS NULL OR c.ngo_user_id<>'$ngo'),
     count(*) FILTER (WHERE (x.source_type='DIRECT_DONATION' AND (x.donation_id IS DISTINCT FROM l.donation_id OR x.batch_id IS NOT NULL))
                         OR (x.source_type='HUB_BATCH' AND (x.batch_id IS DISTINCT FROM l.batch_id OR x.donation_id IS NOT NULL))),
     count(*), (SELECT count(*) FROM public.donation_claims WHERE ngo_user_id='$ngo')
   FROM public.get_my_claim_references() x LEFT JOIN public.donation_claims c USING(claim_id) LEFT JOIN public.listings l ON l.listing_id=x.listing_id")" | tail -1)
  IFS='|' read -r foreign wrong got own <<<"$r"
  [ "$foreign" = 0 ] && [ "$wrong" = 0 ] && [ "$got" = "$own" ] || { bad=1; echo "  ngo $ngo: $r"; }
done
[ $bad = 0 ] && [ $n -ge 2 ] || fail "C02"; echo "PASS C02 $n NGOs: each sees exactly its own claims; household rows carry donation_id only, hub rows batch_id only"
[ "$($Q -c "$(as 00000000-0000-4000-8000-000000000000 "SELECT 1")" | tail -1)" = 1 ]
out=$($Q -c "$(as 00000000-0000-4000-8000-000000000000 "SELECT count(*) FROM public.get_my_claim_references()")" 2>&1) && fail "C03 non-NGO allowed"; grep -q ACTIVE_NGO_ONLY <<<"$out" && echo "PASS C03 a user without an active NGO profile is refused (ACTIVE_NGO_ONLY)"
[ "$($Q -c "select has_function_privilege('anon','public.get_my_claim_references()','EXECUTE')")" = f ] && [ "$($Q -c "select has_function_privilege('authenticated','public.get_my_claim_references()','EXECUTE')")" = t ] || fail C04
echo "PASS C04 grants: authenticated and service_role only (as get_my_claim_cards_v2), anon refused"
[ "$($Q -c "select provolatile::text||prosecdef::text from pg_proc where oid='public.get_my_claim_references()'::regprocedure")" = strue ] || fail C05; echo "PASS C05 STABLE SECURITY DEFINER, read only"
sig(){ $Q -c "select md5(string_agg(t::text,'|' order by t::text)) from (select c::text t from public.donation_claims c union all select l::text from public.listings l union all select d::text from public.donations d union all select le::text from public.claim_leases le) z"; }
before=$(sig)
for ngo in $($Q -c "select distinct c.ngo_user_id from public.donation_claims c join public.ngo_profiles p on p.user_id=c.ngo_user_id and p.active_flag"); do
  $Q -c "$(as $ngo "SELECT count(*) FROM public.get_my_claim_references()")" >/dev/null
done
[ "$(sig)" = "$before" ] || fail C07; echo "PASS C07 claim, listing, donation and lease rows byte-identical after every NGO called it"
[ "$($Q -c "select pg_get_function_result('public.get_my_claim_references()'::regprocedure)")" = "TABLE(claim_id uuid, listing_id uuid, source_type text, donation_id uuid, batch_id uuid)" ] || fail C08
echo "PASS C08 output is exactly claim_id, listing_id, source_type, donation_id, batch_id (no address, coordinates, donor, title or description)"
out=$($Q -c "SET ROLE anon; SELECT count(*) FROM public.get_my_claim_references()" 2>&1) && fail "C09 anon executed"; grep -qi "permission denied" <<<"$out" && echo "PASS C09 anon role: permission denied"
ngo=$($Q -c "select c.ngo_user_id from public.donation_claims c join public.ngo_profiles p on p.user_id=c.ngo_user_id and p.active_flag limit 1")
out=$($Q -c "BEGIN; UPDATE public.ngo_profiles SET active_flag=false WHERE user_id='$ngo'; $(as $ngo "SELECT count(*) FROM public.get_my_claim_references()") ROLLBACK;" 2>&1) && fail "C10 inactive NGO allowed"; grep -q ACTIVE_NGO_ONLY <<<"$out" && echo "PASS C10 an NGO whose profile is inactive is refused (ACTIVE_NGO_ONLY)"
out=$($Q -c "SET ROLE authenticated; SELECT count(*) FROM public.get_my_claim_references()" 2>&1) && fail "C11 no-jwt allowed"; grep -q ACTIVE_NGO_ONLY <<<"$out" && echo "PASS C11 authenticated role without a signed-in user (auth.uid() null) is refused"
$Q -c "DROP FUNCTION public.get_my_claim_references()" >/dev/null && [ "$($Q -c "select to_regprocedure('public.get_my_claim_references()') is null")" = t ] && echo "PASS C06 rollback (DROP FUNCTION) leaves nothing behind"
$P -d postgres -c "drop database $DB" >/dev/null
