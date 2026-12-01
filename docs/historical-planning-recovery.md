# Historical planning recovery

## Current diagnostic

Route Support can submit the saved request and snapshot IDs to the existing owner-scoped saved-result endpoint. Its response is historical advisory data. A missing result, an expired snapshot, a transport failure, and a missing receipt by one request ID all leave the local guard in place.

The [NEW KLSEL diagnostic SQL](../supabase/tests/KLSEL_HISTORICAL_PLANNING_READONLY.sql) checks both reported request ID spellings for the same NGO and reads this incident's snapshot, candidates, digest-matched attestations, route bindings, pickup routes, active task assignments, and linked authorization and start receipts. Run the complete script in the SQL Editor for project `ppwmdsyoesvhgmqiaoxa` with authorized access. If either spelling maps to a different snapshot, that snapshot requires its own check. The advisory lock sample can reveal database activity. An empty sample cannot exclude in-flight worker or database work.

## Expiry and in-flight work

- A new or resumed planning attempt with no saved result reaches `RoutingWorker.fresh()` and fails for an expired snapshot. The final freshness check samples time before ownership and eligibility reads and before candidate submission. A call that passed that check can be delayed before reaching PostgreSQL. The worker journal saves the computed candidate before that last check, so the matrix-only journal is useful evidence about that worker instance.
- `submit_routing_candidate` checks the planner role and requires a sealed snapshot. It holds a lock keyed by the candidate request ID, and has no database-clock expiry check. A delayed call can therefore insert an advisory candidate after expiry, even if the earlier diagnostic read found no candidate and sampled no held lock.
- `authorize_my_routing_candidate` takes the NGO lock and checks the candidate, attestation, ownership and departure against the snapshot horizon. Automatic departure uses the database wall clock after source and vehicle locking. Manual departure must be between the current database time and horizon. `authorize_and_start_my_route` also checks the candidate deadline and delegates to automatic authorization. A fresh authorization or start cannot publish a route from the expired snapshot through these paths. A transaction that passed the time gates before expiry could commit afterward, so a terminal check must also account for those transactions.

The incident's empty query results establish that no corresponding candidate, route or receipt was visible at the time of the read. Before operator-assisted retirement, independently establish that every authorized worker and database writer for this request is known, that no pre-expiry planning or authorization call remains queued or in flight, and that no other writer can subsequently publish for the snapshot. Then recheck the exact snapshot and related rows using a fresh database read. If writer custody or the ability to publish remains uncertain, keep the guard and use a backend-enforced terminal check.

## Local implementation

The [migration](../supabase/migrations/20261201100000_historical_planning_recovery.sql) adds `get_my_historical_planning_recovery(p_request uuid, p_snapshot uuid)`. It applies the authenticated active-NGO checks used by the existing receipt RPCs and requires the exact owner, request and snapshot match. The response includes the owner and both IDs, server check time, horizon end, outcome, and evidence IDs when its locks are available. An incorrect request and a foreign snapshot give the same unavailable response.

| Outcome | Required evidence |
| --- | --- |
| `COMMITTED_ROUTE` | A linked route binding or route row. |
| `CANDIDATE_EXISTS` | A candidate tied to the snapshot, with its attestation status. |
| `EXPIRED_NO_COMMIT` | The snapshot is past its server-calculated horizon, there are no matching candidates, bindings, routes or committed receipts, and authoritative serialization or durable terminal evidence rules out earlier in-flight work and subsequent publication for this snapshot. |
| `UNCONFIRMED` | Missing or conflicting evidence, unverifiable writers, snapshot still eligible, or a race that the check cannot exclude. |

The candidate table's `BEFORE INSERT` trigger takes a snapshot-scoped transaction advisory lock and checks the snapshot's horizon against the database clock. All inserts for the same snapshot use that lock. The existing submission RPC returns an identical persisted candidate before it reaches the trigger. Mismatched replays still fail through the existing request-conflict check.

The migration installs the trigger and the outcome RPC in one transaction. An exclusive lock on the candidate table waits for existing statements that already hold a table lock. A caller that reaches the table after installation encounters the trigger. The outcome RPC requires read committed isolation and tries the snapshot lock before the NGO lock used by authorization and start. A busy lock returns `UNCONFIRMED` immediately. With both locks held, a fresh read checks candidates, digest-matched attestations, route bindings, route rows, and authorization and start receipts. It also checks that the insertion trigger is enabled in every replication mode. An unresolved receipt prevents retirement. After an expired snapshot returns a clean terminal result, the trigger prevents later candidate insertion and the existing authorization deadlines prevent new publication.

Flutter only offers retirement after verifying `EXPIRED_NO_COMMIT`. Confirmation performs a second protected read for the same account and exact saved request. Flutter preserves the full entry and terminal response under the existing per-request history key, verifies the archive and still-matching entry, then removes the active guard. A failed confirmation, a changed entry or identity, incomplete evidence, or a saved combined route operation keeps the guard. Returning from Route Support uses the existing Pickup Routes refresh.

## Deployment and rollback

1. Review the deployed candidate table and the authorization/start functions against the expected schema and writers. Confirm that `extensions.uuid_generate_v5`, the active-NGO profile tables, the immutable snapshot/candidate records, and the per-NGO authorization lock are present. Confirm that authorized route publication goes through those protected functions and that database time is correct.
2. After separate approval, apply the migration before distributing the Flutter build. The migration aborts if it cannot acquire its table lock within five seconds. Treat that as a failed rollout and reschedule it. Verify the trigger is `ALWAYS` enabled, that only `authenticated` has the app-facing execute grant, and that an authorized read returns the expected contract before enabling retirement on the phone.
3. For an app or API rollback, withdraw the app feature or drop only the outcome RPC, keeping the candidate expiry trigger. In-flight reads or previously issued retirement confirmations must be drained. Use the [full rollback script](../supabase/tests/20261201100000_historical_planning_recovery.rollback.sql) only after explicit approval and after verifying that no retired guard relies on the fence. Full rollback restores the original late-insert behavior. It does not restore any phone data.

Run `python -B supabase/tests/historical_planning_recovery_test.py` with PostgreSQL binaries and the `uuid-ossp` extension available to test the migration and rollback in a fresh loopback fixture.

## Android recovery after approval

1. Keep the app data and sign in to the same NEW KLSEL NGO account. From Pickup Routes, open Route Support and check both displayed IDs.
2. Select **Check historical outcome (read only)** after the approved app and backend versions are available. Continue only when the exact request returns `EXPIRED_NO_COMMIT`. Missing advisory output alone leaves the request pending.
3. Confirm retirement for this request. Once the app confirms the archive, return to Pickup Routes and refresh. Verify that Generate Route is available when the ordinary planning requirements are met. Generation remains a separate user action.
