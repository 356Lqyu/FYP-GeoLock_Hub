# Pickup-time rules — local tests (not deployed)

Migration: `supabase/migrations/20261129100000_pickup_time_rules.sql`

- **Hub batches (HUB_BATCH):** the pickup must finish inside one of the hub's operating intervals.
- **Household donations (DIRECT_PICKUP):** the pickup must finish between 09:00 and 18:00, Asia/Kuala_Lumpur time.
- **Service times are unchanged:** 15 minutes at a hub and 10 minutes at a household.
- **Scope:** the rule applies only to snapshots whose policy carries `pickup_time_rule = HUB_OPERATING_HOURS_DIRECT_0900_1800`, which is policy v3. Policy v1 and v2 snapshots, and the routes built from them, behave exactly as before.

| File | Purpose |
| --- | --- |
| `run_pickup_time_rules_local_test.sh` | Rebuilds a disposable local PostgreSQL database and runs the whole sequence below. It never connects to Supabase. |
| `05_reference_old_bodies.sql` | Copies of the deployed `task_window` and `task_digest`, kept for comparison. |
| `20_tests_after_migration.sql` | Tests T01–T07, run in a transaction that is rolled back. |
| `parity_check.py` | The SQL side of the shared SQL/Python cases in `backend/routing/tests/pickup_time_rule_cases.json`. |
| `20261129100000_pickup_time_rules.rollback.sql` | The rollback. It is not a migration. |
| `30_rollback_checks.sql` | Checks the database after the rollback has run. |
| `35_policy_guard_fixture_before_guard.sql` | Creates an NGO and a policy-v2 snapshot request *before* the guard is installed. |
| `40_policy_guard_tests.sql` | Tests G01–G07 for the policy guard, run in a transaction that is rolled back. |
| `20261129110000_routing_policy_guard.rollback.sql` | The rollback for the guard. It is not a migration. |
| `45_policy_guard_rollback_checks.sql` | Checks the database after the guard rollback has run. |
| `KLSEL_PICKUP_HOURS_PREFLIGHT_READONLY.sql` | Read-only checks for NEW KLSEL, to run before any deployment. |

The test sequence is: apply the migration, check that a second run is refused, run T01–T07, run the 22 shared parity cases, roll back, run the rollback checks, then check that a second rollback is refused.

The Python side is `backend/routing/tests/test_pickup_time_rules.py`. It uses the same 22 cases.

**Deployment order (when approved):**

1. Restart the planner and validator workers with the updated `snapshot.py`, because it understands policy v3.
2. Run the read-only preflight on KLSEL. Every row must show `ok = true`.
3. Apply `20261129100000_pickup_time_rules.sql`.
4. Apply `20261129110000_routing_policy_guard.sql`. It refuses to run before step 3.

If step 3 runs before step 1, the old workers ignore the rule. Start Route then refuses their routes, so this fails safely, but no routes start until the workers are updated.

**Limitations:**

- The planner uses only the *earliest* permitted interval inside the 240-minute horizon that can hold the whole service. A later interval in the same horizon is ignored. A pickup may therefore be left unplanned, but it is never placed outside opening hours.
- Two intervals that touch (for example 20:00–24:00 and 00:00–02:00) are not merged. A service cannot straddle the boundary between them.
- The hours are the ones captured in the snapshot. A change to a hub's hours after sealing does not make that snapshot stale, because `task_digest` ignores the field so that existing routes stay valid.
- A hub with invalid or missing `operating_hours` gets no pickup window under v3.
- `routing_private.policies` is append-only. The rollback therefore adds a v2-equivalent policy instead of deleting v3. Re-applying the migration after a rollback needs a new migration file, because the guards refuse a second run.

## Policy guard (`supabase/migrations/20261129110000_routing_policy_guard.sql`)

`public.begin_my_routing_snapshot` now refuses a **new** snapshot request whose `p_policy` is not the active policy, with the error `ROUTING_POLICY_SUPERSEDED`. The active policy is the newest `routing_private.policies` row by `(created_at DESC, policy_id)`, which is the same row `get_my_routing_overview` gives the app.

**What does not change:**

- An existing `request_id` still replays its stored snapshot, because the replay branch runs before the guard.
- Sealing, planning, validation, Start Route, dispatch and route recovery never call this function. Existing v1/v2 snapshots, candidates and routes therefore continue unchanged.
- The signature, owner, `SECURITY DEFINER`, settings and grants are checked to be unchanged.

**Rollback:**

- **Guard alone:** restores the previous body, so any stored policy is accepted again. The guard can be re-applied afterwards.
- **Both rollbacks:** order does not matter. With the guard kept, a pickup-time rollback makes the reinstated v2-equivalent policy the newest row, so the app is given it and may use it, while v3 and the original v2 id are refused.

**App note:** if an NGO's Routes page was loaded before the migration, Generate Route sends the old policy id and is refused (status `rejected`, generic error). Reopening the page fetches v3. The current Generate Route flow does not get stuck, because a rejected planning request is archived automatically on the next attempt.
