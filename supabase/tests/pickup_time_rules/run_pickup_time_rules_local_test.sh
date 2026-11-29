#!/bin/bash
# Local disposable-database test. Never points at Supabase.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
MIG=${MIG:-$HERE/../../migrations/20261129100000_pickup_time_rules.sql}
GUARD=${GUARD:-$HERE/../../migrations/20261129110000_routing_policy_guard.sql}
RB=$HERE/20261129100000_pickup_time_rules.rollback.sql; GRB=$HERE/20261129110000_routing_policy_guard.rollback.sql; DB=${1:-pt_local}
P="-h /tmp/pgip -p 55433 -U postgres -X -v ON_ERROR_STOP=1"
expect_fail() { # file tag label
  if psql $P -d $DB -q -f "$1" 2>/tmp/pt_fail.txt; then echo "FAIL $3 accepted"; exit 1; fi
  grep -o "$2[A-Z_]*" /tmp/pt_fail.txt | head -1 | sed "s/^/PASS $3 refused: /"; }
(cd "${HARNESS:-/home/claude/itemphotos}" && ./rebuild.sh "$DB")
psql $P -d $DB -q -f "$HERE/05_reference_old_bodies.sql"
expect_fail "$GUARD" POLICY_GUARD_ "G00 policy guard before pickup-time rules"
psql $P -d $DB -q -f "$MIG" && echo "PASS M01 migration applied"
expect_fail "$MIG" PICKUP_HOURS_ "M02 second run"
psql $P -d $DB -q -f "$HERE/35_policy_guard_fixture_before_guard.sql" && echo "PASS F01 pre-guard v2 snapshot request created"
psql $P -d $DB -q -f "$GUARD" && echo "PASS G00 policy guard applied"
expect_fail "$GUARD" POLICY_GUARD_ "G00 second guard run"
psql $P -d $DB -At -f "$HERE/20_tests_after_migration.sql" | grep -E '^[0-9]+\|' | sed 's/^[0-9]*|//'
psql $P -d $DB -At -f "$HERE/40_policy_guard_tests.sql" | grep '^PASS'
python3 "$HERE/parity_check.py" $DB "$HERE/../../../backend/routing/tests/pickup_time_rule_cases.json" | tail -1
psql $P -d $DB -q -f "$GRB" && echo "PASS GR0 guard rollback applied"
psql $P -d $DB -q -f "$HERE/45_policy_guard_rollback_checks.sql" 2>&1 | grep -o 'PASS.*'
expect_fail "$GRB" POLICY_GUARD_ROLLBACK_ "GR2 second guard rollback"
psql $P -d $DB -q -f "$GUARD" && echo "PASS GR3 guard re-applied after its rollback"
psql $P -d $DB -q -f "$RB" && echo "PASS R00 pickup-time rollback applied while the guard is installed"
psql $P -d $DB -At -c "SET request.jwt.claim.sub='99999999-0000-4000-8000-000000000001'; SET request.jwt.claim.role='authenticated';
 SELECT CASE WHEN (public.begin_my_routing_snapshot(gen_random_uuid(),(public.get_my_routing_overview()->>'policy_id')::uuid,NULL)->>'policy_id')
   =(SELECT policy_id::text FROM routing_private.policies ORDER BY created_at DESC,policy_id LIMIT 1)
   AND NOT (SELECT body ? 'pickup_time_rule' FROM routing_private.policies ORDER BY created_at DESC,policy_id LIMIT 1)
 THEN 'PASS GR4 with guard kept, the app gets and may use the reinstated v2-equivalent policy' END;" | grep PASS
psql $P -d $DB -q -f "$GRB" && echo "PASS GR5 guard rollback applied"
psql $P -d $DB -q -f "$HERE/30_rollback_checks.sql" 2>&1 | grep -o 'PASS.*'
expect_fail "$RB" PICKUP_HOURS_ROLLBACK_ "R02 second rollback"
echo "ALL LOCAL PICKUP-TIME-RULE AND POLICY-GUARD CHECKS PASSED"
