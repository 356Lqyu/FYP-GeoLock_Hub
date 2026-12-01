# Claim-time pickup-window check (local, not deployed)

Migration: `supabase/migrations/20261130100000_claim_pickup_window.sql`
Rollback:  `20261130100000_claim_pickup_window.rollback.sql` (this folder)

`claim_listing` refuses a claim with outcome `INELIGIBLE` and reason
`PICKUP_WINDOW_UNAVAILABLE` when no permitted pickup can finish before the lease
that claim would receive expires. The check is `routing_private.claim_pickup_window`:

- It reuses `routing_private.task_window` and `permitted_pickup_interval` (routing
  policy v3). The horizon is replaced by the 360-minute lease.
- It applies the per-task lease rule of `routing_private.admissible`: the earliest
  service completion plus the 15-minute dispatch margin must be strictly before
  lease expiry.
- It reads the hub row `FOR SHARE`, so it always uses the committed hours.

## Local test files

| File | What it tests |
|---|---|
| `10_fixtures.sql` | test fixtures and helpers (`test_cw` schema; one test-only road-eligibility stub) |
| `20_window_boundary_tests.sql` | B01–B21: deterministic timestamps; household and hub boundaries, availability, expiry, midnight, 24:00, invalid hours, privileges |
| `30_claim_integration_tests.sql` | I01–I10: `claim_listing` end to end; no partial rows, audit, replay, latest hours, fail closed, conflict priority, lease recovery |
| `40_concurrency_tests.sh` | C01–C06: real concurrent sessions; one winner, in-flight hub-hours updates, no deadlock |
| `50_rollback_tests.sh` | R01–R07: guard, rollback, re-apply |
| `rebuild.sh` | builds a disposable DB from the template `cw_base` |

`cw_base` is the PG16 harness variant of `GeoLock_Hub_Complete_Setup.sql`, plus the
Supabase stubs and `90_spatial_and_eligibility_stubs.sql`. That template is not
part of this repository.

`KLSEL_CLAIM_WINDOW_PREFLIGHT_READONLY.sql` is a read-only check to run on NEW KLSEL
before any deployment.
