# Started-stop source check (20261130110000)

Fixes the false "This donation or claim changed after planning. Remove it from the
route to continue." on the stop that is being picked up. Start Route / start_pickup
move the stop's donations CLAIMED -> PICKUP_IN_PROGRESS (and bump updated_at);
`routing_private.project_remaining` compared that with the planning digest and reported
`SOURCE_STALE`. The fix accepts exactly that transition for a DISPATCHED stop, and
only while every donation row is still the version written by the dispatch transaction
(`xmin` = `routing_private.items.dispatch_xid`, helper `dispatch_untouched`). Any later
write, including a timestamp-only update, keeps the stop stale. Every other field is
still compared, and unstarted stops keep the strict rule.

| File | Purpose |
|---|---|
| `../../migrations/20261130110000_started_stop_source_check.sql` | migration (guarded; transactional) |
| `20261130110000_started_stop_source_check.rollback.sql` | restores the reviewed body (md5 `dd7acd39…`), drops the helper |
| `20_started_stop_tests.sql` | S01–S25 on a copy of a DB that contains routes started through the real RPCs |
| `30_route_read_e2e.sh <db>` | app-level `get_my_authorized_route` read as the owning NGO (fake clock) |
| `40_rollback_tests.sh` | R00–R08 rollback / re-apply / guard tests |
| `KLSEL_STARTED_STOP_PREFLIGHT_READONLY.sql` | read-only checks before deployment |

The local tests run on the disposable PostgreSQL 16 cluster used for the earlier Start
Route end-to-end tests (`/tmp/pgfc`, port 55434, database `e2e`, fake clock via
LD_PRELOAD). They are not runnable from a fresh clone without that cluster.
