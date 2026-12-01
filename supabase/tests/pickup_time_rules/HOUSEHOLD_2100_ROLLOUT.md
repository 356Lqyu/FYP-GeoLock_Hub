# Direct Household Pickup v4 rollout

Target Supabase project **NEW KLSEL (`ppwmdsyoesvhgmqiaoxa`)**. This procedure
requires activation approval. The preflight and postflight are read-only and
can be run independently of activation.

## Recorded NEW KLSEL preservation baseline

The operator supplied these values from the v4 preflight cohort query.

| Field | Recorded value |
| --- | --- |
| Cohort cutoff UTC | `2026-11-30 10:48:00.804587+00` |
| v3 snapshots | `9` |
| Snapshot fingerprint | `678877b651e7ee8aad91b6a7e34cc6d5` |
| v3 routes | `3` |
| Route fingerprint | `0ea1f321a597da741bc3ae918cb723de` |

Use this exact cutoff and all four count and fingerprint values for the
postflight comparison. Keep later preflight results as a separate record.

## Latest operator-reported preflight

- Four function hashes and eleven named database checks passed.
- Active rule is v3. Policy ID `1202cfb7-3943-42c0-8663-89ef520fc3aa` has
  digest `7ab3eaf8fd78170747ffbaa1dbd36c1862770819fae2f37ecd75327321374e96`.
- The later cohort cutoff `2026-11-30 10:51:37.409988+00` returned the same
  counts and fingerprints as the recorded preservation baseline.

## Worker readiness record

- Reviewed checkout `main-lqy` at `eeefe138fb08e5a70911651286bc2f64e9a8c25e`
  with the local v4 changes. `backend/routing/snapshot.py` SHA-256 is
  `a5845a685288db0a652ddf9bd5bde2c41c90c12b84251785b9f6b92bfa5f67b5`.
  Nine offline pickup-time tests passed in `.venv-stage8`.
- Both worker processes and listeners were absent at the latest check.
  The first step of the approved operation is to recheck that both ports are
  free and confirm the operator has accounted for earlier client requests.
- Both encrypted profiles, the password-free service file, and the state
  marker point to NEW KLSEL. The cached graph
  `19c44bd2-8871-4eca-bf6b-4262f1bf766d` matched the approved manifest and its
  on-disk SHA-256 seal. The worker journal is present.

## Before activation

1. In the confirmed NEW KLSEL project, run
   [the v4 preflight](KLSEL_HOUSEHOLD_2100_PREFLIGHT_READONLY.sql) with the
   operator role intended to apply the migration. Require every `ok` value to
   be true across the four function-hash rows and the eleven named checks.
   Stop on any failed or missing check. Save the full output and active policy
   ID and digest. The November 29 preflight is for the v3 rollout.
2. Identify the reviewed worker checkout and record the hash of
   `backend/routing/snapshot.py`. Confirm that the offline pickup-time tests
   pass with the worker environment.

   ```powershell
   Get-FileHash backend/routing/snapshot.py -Algorithm SHA256
   & .\.venv-stage8\Scripts\python.exe -B -m unittest backend.routing.tests.test_pickup_time_rules
   ```

3. In an approved quiet window, let in-flight planner and validator requests
   finish. The health endpoints expose no request counter. Confirm client
   submissions are paused and review both terminals for unfinished requests.
   Use socket inspection as a cross-check. Stop the existing planner, then the
   validator, with `Ctrl+C` in their original terminals. Verify the listeners
   are gone before starting replacements. If both workers are already stopped,
   verify the process and port inventory and skip the stop steps.
   Preserve the KLSEL profiles, worker state and frozen graph cache.
   Start the validator first and the planner second, each in its own terminal
   from the reviewed checkout. Use the approved activation reference and retain
   any already-approved worker workflow flags.

   ```powershell
   .\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode validator -Activate -ApprovalRef '<approved reference>'
   .\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -Activate -ApprovalRef '<approved reference>'
   ```

   The operator enters the existing database passwords into the hidden native
   console prompts. The validator asks for its validator login. The planner
   asks for the graph and planner logins. Keep the encrypted profiles and
   password-free pooler service file in place.

4. Check `http://127.0.0.1:8788/health` and `http://127.0.0.1:8787/health`.
   Both must return `ACTIVE` and `ppwmdsyoesvhgmqiaoxa`. Confirm the port
   listeners are the new processes started from the reviewed checkout. The
   health response reports the environment and activation state. The process
   start and checkout identify the running build. If either worker fails to
   start or reports the wrong project or state, stop the rollout with v3 still
   active. If recovery is approved, drain and stop any replacement listeners,
   then run the same start commands from the last known-good v3 worker checkout
   with its worker environment. Start the validator first. Verify both health
   endpoints before reopening submissions. Keep the reviewed v4 checkout and
   reuse the same NEW KLSEL profiles, cache, and journal during recovery.

### Worker fallback checkout

If an existing approved v3 checkout is unavailable, prepare this isolated
recovery copy from the repository root. This is a local operation. Run the
same validator-first launch sequence from `$recovery` only after approval.

```powershell
$repo = (Get-Location).Path
$recovery = Join-Path $repo '.tmp\household-v3-worker-recovery'
if (Test-Path -LiteralPath $recovery) { throw 'Choose an unused recovery directory.' }
New-Item -ItemType Directory -Path $recovery | Out-Null
$archive = Join-Path $recovery 'workers.tar'
git -c core.autocrlf=false archive --format=tar "--output=$archive" eeefe138fb08e5a70911651286bc2f64e9a8c25e backend/routing
if ($LASTEXITCODE -ne 0) { throw 'Could not archive v3 worker source.' }
tar.exe -xf $archive -C $recovery
if ($LASTEXITCODE -ne 0) { throw 'Could not extract v3 worker source.' }
$hash = (Get-FileHash (Join-Path $recovery 'backend\routing\snapshot.py') -Algorithm SHA256).Hash
if ($hash -ne 'd2882d9915320cee963b3428d813b731c24f6407e0e85a073476825abb4920fe') {
    throw 'Recovery snapshot source hash mismatch.'
}
New-Item -ItemType Junction -Path (Join-Path $recovery '.venv-stage8') -Target (Join-Path $repo '.venv-stage8') | Out-Null
Set-Location $recovery
& .\.venv-stage8\Scripts\python.exe -B -m unittest backend.routing.tests.test_pickup_time_rules
if ($LASTEXITCODE -ne 0) { throw 'v3 offline checks failed.' }
```

## Activation and verification

1. Refresh the read-only preflight immediately before activation. Check the
   prerequisites again and retain the recorded preservation baseline. Apply only
   [`20261130140000_household_pickup_2100.sql`](../../migrations/20261130140000_household_pickup_2100.sql)
   through the approved migration mechanism and record it under its own version.
   Applying every pending migration would also include the separate contact
   feature while it is pending.
2. In [the v4 postflight](KLSEL_HOUSEHOLD_2100_POSTFLIGHT_READONLY.sql), set the
   session-local cohort cutoff to `2026-11-30 10:48:00.804587+00`. Run the script as
   read-only. Require every `ok` value to be true and compare both fingerprints
   and counts. Investigate discrepancies before releasing the app. Snapshots
   or bindings committed concurrently can affect the comparison, so use a quiet
   window for the preflight and postflight pair.
3. Release a Flutter build scoped to the approved hours change. Check that it
   shows 09:00–21:00 MYT when the overview advertises v4. The SQL postflight
   exercises the time windows with synthetic observations, without creating
   a live route, claim or pickup.

The cutoff is the service completion deadline. At 10 minutes of service, a
20:50 MYT household service start fits exactly. Travel, availability and lease
checks can require an earlier start. Hub pickups still use registered hub
hours. Sealed v3 snapshots and routes continue to use their captured cutoff.

## Rollback after activation

Use an approved follow-up migration that appends a new active policy row with a
new request ID. Copy the original v3 body by its recorded policy ID after
verifying the recorded digest. Verify that the new row is newest under `(created_at, policy_id)` and
that new work uses the v3 rule. Keep both rule readers and the v4 database
functions deployed so existing v4 snapshots and routes still work. Retain all
prior policy rows, snapshots, candidates, validations and route bindings.

The forward migration is transactional. If its guard fails before commit,
investigate the prerequisite mismatch before attempting activation again.
