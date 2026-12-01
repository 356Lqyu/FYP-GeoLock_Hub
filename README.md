# GeoLock Hub

GeoLock Hub coordinates in-kind donations between donors, NGOs and community hubs in
Kuala Lumpur, Selangor and Putrajaya. It prevents duplicate pickup claims, checks that an
NGO may serve a donation by road distance, recovers expired claims safely, aggregates
donations at community hubs, and plans NGO collection routes with Google OR-Tools CP-SAT
checked by an independent validator.

| Part | Technology | Folder |
| --- | --- | --- |
| Mobile app (donor, NGO, hub admin) | Flutter (Android) | `frontend/geolock_hub_app/` |
| Database, Auth, Storage, business rules | Supabase PostgreSQL 17 + PostGIS + pgRouting + pg_cron | `supabase/` |
| Route planner and independent validator | Python 3.12, OR-Tools CP-SAT, Windows | `backend/routing/` |
| AI hub-ranking API (advisory only) | Python FastAPI, hosted on Render | `ai hub ranking/api/` |
| Experiments E1–E4, benchmark, baselines | Python, PostgreSQL | `experiments/`, `benchmark dataset/`, `baseline implementation/`, `public dataset/` |

**Design rule.** Correctness decisions (eligibility, claim success, lease expiry and recovery,
route feasibility, route start) are deterministic and enforced inside PostgreSQL. The AI ranking
and the route optimiser only *propose*; the database decides. See [MF.md](MF.md) for the
methodology summary.

---

## 1. Repository layout

```text
README.md                    this guide
MF.md                        methodology and feature summary
frontend/geolock_hub_app/    Flutter app
backend/routing/             planner + validator workers (Windows), offline tests
ai hub ranking/              AI hub-ranking model, training code and the FastAPI service (api/)
supabase/
  GeoLock_Hub_Complete_Setup.sql   ONE file that builds the whole current database
  road_network/                     OSM road-network build, import and graph-freeze tools
  migrations/                       historical change records (not the install procedure)
  tests/                            current SQL and offline regression tests
experiments/                 E1–E4 (frozen evidence: code, inputs, raw results, provenance)
benchmark dataset/           frozen benchmark dataset and generator (input to E1–E4)
baseline implementation/     the seven baselines used by E1–E4
public dataset/              public inputs (NGO list, district population)
docs/                        only research-preservation files whose paths are fixed by experiment code
e2_sync.zip                  E2 package (kept unchanged)
```

Current live environment: Supabase project **NEW KLSEL** (`ppwmdsyoesvhgmqiaoxa`), road-network
snapshot `OSM-OPS-20261018-KLSEL`, frozen routing graph `19c44bd2-8871-4eca-bf6b-4262f1bf766d`.

---

## 2. Supabase database

### 2.1 Fresh installation (new Supabase project)

Run these steps in order. They need the project owner (`postgres`) role.

1. **Create the database objects.** Open the SQL Editor and run
   [`supabase/GeoLock_Hub_Complete_Setup.sql`](supabase/GeoLock_Hub_Complete_Setup.sql) once.
   - It runs as a single transaction.
   - It refuses to run if GeoLock objects already exist.
   - It creates the extensions, the eight application roles (with no passwords), all
     tables, functions, triggers, RLS policies and grants.
   - It also creates the storage bucket and its policies, the four `pg_cron` jobs, the seed
     configuration, 7 donation categories and routing policies v1–v3. v3 is the active policy.
2. **Set the login-role passwords.** In the SQL Editor:
   ```sql
   ALTER ROLE geolock_graph_login PASSWORD '<secret>';
   ALTER ROLE geolock_planner_login PASSWORD '<secret>';
   ALTER ROLE geolock_validator_login PASSWORD '<secret>';
   ALTER ROLE geolock_resolution_operator_login PASSWORD '<secret>';
   ```
   Never store these passwords in Git.
3. **Import the road network and freeze the routing graph.** Follow
   [`supabase/road_network/README.md`](supabase/road_network/README.md):
   ```powershell
   python -m pip install -r supabase/road_network/requirements.txt
   python supabase/road_network/import_operational_road_network.py
   psql "<owner connection>" -f supabase/road_network/freeze_kl_selangor_graph.sql
   ```
   The dataset (205,524 nodes and 454,178 edges) is in `supabase/road_network/output/`.
4. **Bind claim eligibility to your frozen graph.** Run the template in section 9 at the end of
   the setup file, filled in with your row from `routing_private.graphs`. Until you do this,
   road-distance eligibility fails closed.
5. **Configure the Supabase dashboard.** These settings are not stored in SQL:
   - Auth: site URL, redirect URLs and email templates.
   - The publishable API key, which goes in the Flutter config (section 3).

The setup file was generated from NEW KLSEL and verified object by object against it. See
section 8 for the results and limits.

### 2.2 Migrations

`supabase/migrations/` keeps the dated change history and the reviewed incremental changes.
**Do not replay it to build a new database.** It does not contain the full schema; use the
setup file. See [`supabase/migrations/README.md`](supabase/migrations/README.md).

---

## 3. Flutter app

Requirements:
- Flutter SDK, the Android SDK and a physical Android phone with USB debugging.
- The Google Maps key in `frontend/geolock_hub_app/android/local.properties` as
  `google.maps.apiKey=...`. Never commit this file.

1. Create the app configuration, once. Copy `klsel-config.example.json` to `klsel-config.json`
   in `frontend/geolock_hub_app/`. Then fill in the NEW KLSEL **publishable** key.
   - `klsel-config.json` is git-ignored.
   - Never use a secret or service-role key.
   - `GEOLOCK_ROUTING_API_URL` stays `http://127.0.0.1:8787`.
2. Build and run:
   ```powershell
   Set-Location .\frontend\geolock_hub_app
   flutter pub get
   $adb = Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
   & $adb devices -l
   & $adb -s <device-id> reverse tcp:8787 tcp:8787     # planner on the laptop
   flutter run --debug -d <device-id> --dart-define-from-file=klsel-config.json
   ```
3. Run the tests:
   ```powershell
   flutter analyze
   flutter test
   ```

How the app behaves:
- The app checks the planner's `/health` and refuses a planner whose `project_ref` is not
  `ppwmdsyoesvhgmqiaoxa`.
- Generate Route only creates a proposal. Start Route calls the database RPC
  `authorize_and_start_my_route`, which authorises the route and dispatches it in one transaction.

---

## 4. Routing workers (planner and validator, Windows)

The planner (port 8787) builds routes with FCFS, Nearest Neighbour and CP-SAT. The validator
(port 8788) is a separate process that rechecks the CP-SAT proposal from the database before
the app shows it. Details are in [`backend/routing/README.md`](backend/routing/README.md).

### Household pickup hours

Routing policy v4 allows Direct Household Pickup from **09:00 to 21:00 MYT**.
The full 10-minute service must fit, so 20:50 is the latest possible service
start. Travel, donor availability, listing expiry or the lease can require an
earlier start. Community Hub Collection continues to use each hub's registered
hours and 15-minute service time. The six-hour claim lease and the 15-minute
dispatch margin still apply.

For an approved rollout, update both workers before applying the
[household pickup migration](supabase/migrations/20261130140000_household_pickup_2100.sql).
New claims and snapshots then use v4. Existing snapshots and routes use their
captured policy, so v3 retains 18:00 and v1/v2 keep their original behavior.
Flutter reads the active rule from the routing overview. If v4 has been used
and activation needs to be reversed, publish a new active policy using v3
settings and keep support for both rules so v4 snapshots remain readable.

**Setup, once per laptop:**
```powershell
Set-Location <path-to-your-clone>      # the folder that contains this README
py -3.12 -m venv .venv-stage8            # skip if it already exists
& .\.venv-stage8\Scripts\python.exe -m pip install -r .\backend\routing\requirements.txt
.\backend\routing\windows\Save-WorkerConfig.ps1 -Environment KLSEL
.\backend\routing\windows\Test-LocalRoutingSetup.ps1 -Environment KLSEL
```
- `Save-WorkerConfig.ps1` writes profiles and a password-free `pg_service.conf` to
  `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL`, which is outside Git. It refuses to overwrite an
  existing profile.
- The native connection requires libpq 17.11 at `C:\Program Files\PostgreSQL\17\bin\libpq.dll`.

**Start (each command in its own terminal; keep both open):**
```powershell
# Terminal 1 – validator
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode validator -Activate -ApprovalRef '<approved reference>'
# Terminal 2 – planner. First time on a machine only: build the graph cache (read-only, starts no server):
#   .\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -WarmGraph -ApprovalRef '<approved reference>'
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -Activate -ApprovalRef '<approved reference>'
# Terminal 3 – health: both must report ACTIVE and project_ref ppwmdsyoesvhgmqiaoxa
Invoke-RestMethod http://127.0.0.1:8788/health
Invoke-RestMethod http://127.0.0.1:8787/health
```

Rules:
- Always pass `-Environment KLSEL`. The script defaults to the historical DEV environment.
- Do not pass `-GraphId`; KLSEL pins its own graph.
- Never start a second listener on an occupied port.
- Stop a worker with Ctrl+C in its own terminal.
- Keep `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL\state` (journal and graph cache) intact.
- `ACTIVE` means the HTTP service is enabled. It does not prove that a route is feasible.

**Offline tests** (no database needed):
```powershell
$env:PYTHONDONTWRITEBYTECODE = "1"
& .\.venv-stage8\Scripts\python.exe -B -m unittest discover -s backend/routing/tests -t . -v
```

---

## 5. AI hub-ranking API

When a donor chooses a drop-off hub, the app sends the donation to this service. The service
ranks only the hubs that the database already marks as feasible.
- The service is hosted at `https://geolock-hub-ranking.onrender.com`. The URL is set in
  `frontend/geolock_hub_app/lib/hub_admin/hub_service.dart`.
- If the service is unavailable, the app falls back to nearest-first ordering.
- Booking always goes through `reserve_hub_capacity`, which rechecks every rule in the database.

Run it locally:
```powershell
py -m venv .venv
.venv\Scripts\activate
pip install -r "ai hub ranking/api/requirements.txt"
copy "ai hub ranking\api\.env.example" "ai hub ranking\api\.env"   # Supabase URL + publishable key
cd "ai hub ranking/api"
uvicorn main:app --host 0.0.0.0 --port 8000                          # http://localhost:8000/health
```
- Render builds the service from `ai hub ranking/api/Dockerfile`. A `render.yaml` blueprint is
  not in this repository.
- Model training and evaluation are covered in [`ai hub ranking/README.md`](ai%20hub%20ranking/README.md).
- Endpoints and the feature mapping are covered in [`ai hub ranking/api/README.md`](ai%20hub%20ranking/api/README.md).

---

## 6. Experiments E1–E4

All four experiments use the frozen benchmark in `benchmark dataset/dataset/`, which is checked
against the SHA-256 values in its generation manifest. Start with
[`experiments/README.md`](experiments/README.md). Each experiment folder has its own README with
step-by-step commands.

| | Question | Run (from the repository root) |
| --- | --- | --- |
| E1 | AI hub ranking vs Nearest-Hub / Random Hub | `python experiments/e1/ai_hub_ranking/source_code/run_ai_hub_ranking.py`, then `python experiments/e1/experiment_result/source_code/e1_compare.py` |
| E2 | Protected claim with lease recovery vs two claim baselines | `.venv-e2`; verify published results offline: `& .\.venv-e2\Scripts\python.exe -B experiments/e2/run_e2.py --verify-latest`; full run: see `experiments/e2/README.md` |
| E3 | Community hub aggregation vs direct household pickup | `python experiments/e3/hub_aggregation/source_code/run_hub_aggregation.py`, then `python experiments/e3/experiment_result/source_code/e3_compare.py` |
| E4 | OR-Tools CP-SAT routing vs Nearest-Next / FCFS | official result: run `ac0a37ac5be0479da31a52f8b4012294`; `.venv-e4` (Python 3.13.9); `& .\.venv-e4\Scripts\python.exe -B experiments/e4/run_e4.py --verify-active` |

The experiment folders are frozen evidence. Do not edit their code, inputs, results, manifests
or `published_provenance/`. `docs/` keeps the few research-preservation files that experiment
code reads by fixed path; see [`docs/README.md`](docs/README.md).

---

## 7. Tests

| Area | Command |
| --- | --- |
| Routing planner and validator (incl. distance tolerance and pickup-time rules) | `& .\.venv-stage8\Scripts\python.exe -B -m unittest discover -s backend/routing/tests -t . -v` |
| SQL: pickup-time rules (policy v3), policy guard, item photos | `supabase/tests/pickup_time_rules/`, `every_item_photo/`, `item_level_donation_photos/` (local disposable PostgreSQL; see each README) |
| SQL vs Python pickup-time parity | `python supabase/tests/pickup_time_rules/parity_check.py <db> backend/routing/tests/pickup_time_rule_cases.json` |
| Claim, recovery and lifecycle contracts | `python -m unittest` on the `*_contract_test.py` files in `supabase/tests/` |
| Flutter | `flutter analyze` and `flutter test` in `frontend/geolock_hub_app` |
| E4 published results | `& .\.venv-e4\Scripts\python.exe -B experiments/e4/run_e4.py --verify-active` |

Tests never connect to the live database unless their README says so explicitly.

---

## 8. Consolidated setup SQL: verification and limits

`supabase/GeoLock_Hub_Complete_Setup.sql` was generated from NEW KLSEL, which was read with
catalog queries only.
- **Object comparison.** A per-object fingerprint (functions, tables, columns, constraints,
  indexes, triggers, RLS policies, grants, roles, schemas) matches NEW KLSEL. The only
  difference is that the claim-eligibility radius function is installed unbound on purpose
  (step 4 above).
- **Fresh build.** The file builds without errors on an empty PostgreSQL 16 database with stubs
  for the Supabase `auth`/`storage` schemas and for `cron`. It refuses a second run.
  - On that build, the policy v3, policy-guard and SQL/Python parity tests pass.
  - It has **not yet** been executed on a real PostgreSQL 17 server with PostGIS, pgRouting and
    pg_cron. The spatial column types, the two GiST indexes and the `cron.schedule` calls are
    copied from NEW KLSEL's catalog but were skipped in the stub build.
  - Run it on a disposable PostgreSQL 17 or Supabase environment before relying on it for a new
    production project.
- **Not in the file.** Auth settings, API keys, login passwords, worker profiles, storage
  objects (photos) and operational data. Real records are deliberately excluded.

---

## 9. Maintenance notes

- **2026-11-29: independent validator distance tolerance (commit `643c5acf`).**
  - CP-SAT reports its integer objective as a floating-point number, which can be one unit in
    the last place off (for example `3163510.0000000005` mm against an actual `3163510` mm).
  - `backend/routing/validator/validation.py` now accepts a reported distance within
    0.000001 mm, the same tolerance as its other bound checks.
  - Regression tests: `backend/routing/tests/test_validation_distance_tolerance.py`.
  - This is **post-experiment maintenance**. E4 was rerun afterwards with the current code. That
    run, `ac0a37ac5be0479da31a52f8b4012294` (29 Nov 2026), is the **official active E4 result**.
    Its inputs, settings and all 300 route plans are identical to the earlier runs; only planning
    times differ. Earlier E4 runs and their provenance files are kept only in Git history
    (commit `643c5acf`).
- **2026-11-29: repository cleanup.** The DEV-era material was moved out of this repository
  into an external archive, with original relative paths and SHA-256 manifests preserved:
  - stage proposals, investigations and audits from `docs/`;
  - `scripts/`;
  - the `geolock-v3-*` OLD DEV schema exports;
  - the DEV-dependent `supabase/tests` and `review-only/` packages;
  - `STARTUP_GUIDE.md`.

  The DEV connection profile and the stage 8 test fixtures used by `backend/routing/tests`
  were relocated byte-for-byte to `backend/routing/tests/fixtures/stage8_dev/`. The pre-cleanup
  state is tagged `pre-cleanup-20261129`.
- The historical DEV environment (`-Environment DEV`) is kept in the worker code but is not used.
