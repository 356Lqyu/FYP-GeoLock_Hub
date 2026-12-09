# GeoLock Hub

GeoLock Hub is a donation-coordination platform for donors, NGOs and community hubs in Kuala
Lumpur, Selangor and Putrajaya. It prevents duplicate pickup claims, checks NGO eligibility by
road distance, recovers expired claims safely, aggregates small donations at community hubs and
plans NGO collection routes with Google OR-Tools CP-SAT, checked by an independent validator.

**Contents**

1. [Project Overview](#1-project-overview)
2. [Key Features](#2-key-features)
3. [Technologies and System Architecture](#3-technologies-and-system-architecture)
4. [Project Structure](#4-project-structure)
5. [Getting Started — Windows and Android](#5-getting-started--windows-and-android)
6. [How to Use GeoLock Hub](#6-how-to-use-geolock-hub)
7. [Experiments and Research](#7-experiments-and-research)
8. [Troubleshooting](#8-troubleshooting)
9. [Additional Documentation](#9-additional-documentation)

---

## 1. Project Overview

GeoLock Hub was developed as a Final Year Project. Several NGOs collect in-kind donations from the
same area, so a donation must never be claimed or collected twice, and an abandoned claim must be
released safely. Small donations are dropped at community hubs and collected in batches; larger
ones are collected from the donor's home.

**Design rule.** Correctness decisions (eligibility, claim success, lease expiry and recovery, route
feasibility, route start) are deterministic and enforced inside PostgreSQL. The AI hub ranking and
the route optimiser only *propose*; the database decides. See [MF.md](MF.md) for the methodology
summary.

## 2. Key Features

- **Donations with item photos.** Donors list each item with a photo. Donations under 10 kg go to a
  community hub; donations of 10 kg or more are collected from the donor's home.
- **Road-distance eligibility.** An NGO sees and claims only listings within 20 km by road.
- **Protected claiming and lease recovery.** Each listing has at most one active owner; a claim
  holds a 6-hour lease, and an expired claim is released safely so another NGO can claim it.
- **Community hub aggregation.** Donors book hub capacity (`reserve_hub_capacity`, rechecked in the
  database); hubs receive drop-offs and publish batches of 3–5 donations (at most 30 kg, one
  category) as a single listing.
- **AI hub ranking (advisory).** A trained model ranks only the hubs the database already marks as
  feasible; when the ranking service is not used or unavailable, the app lists hubs nearest-first.
  With the NEW KLSEL configuration the app calls the service only if `GEOLOCK_APPROVED_KLSEL_AI_URL`
  is set to a verified HTTPS service for that project. The supplied `klsel-config.json` does not set
  it, so the demonstration uses nearest-first ordering. (The hosted service,
  `https://geolock-hub-ranking.onrender.com`, is configured in the repository for the earlier DEV
  project.)
- **Route planning with independent validation.** The planner compares FCFS, Nearest Neighbour and
  CP-SAT; a separate validator rechecks the proposal; Start Route authorises and dispatches it in
  one database transaction.
- **Role-based Android app** for donors, NGO staff and hub administrators.

## 3. Technologies and System Architecture

| Part | Technology | Folder |
| --- | --- | --- |
| Mobile app (donor, NGO, hub admin) | Flutter (Android) | `frontend/geolock_hub_app/` |
| Database, Auth, Storage, business rules | Supabase PostgreSQL 17 + PostGIS + pgRouting + pg_cron | `supabase/` |
| Route planner and independent validator | Python 3.12, OR-Tools CP-SAT, Windows | `backend/routing/` |
| AI hub-ranking API (advisory only) | Python FastAPI, hosted on Render | `ai hub ranking/api/` |
| Experiments E1–E4, benchmark, baselines | Python, PostgreSQL | `experiments/`, `benchmark dataset/`, `baseline implementation/`, `public dataset/` |

```text
Android phone (GeoLock Hub app, debug build)
   |-- Supabase Auth, database functions and Storage (HTTPS) --> Supabase project NEW KLSEL
   |-- hub ranking (HTTPS, optional; off in the KLSEL demo) --> AI hub-ranking API on Render
   |-- http://127.0.0.1:8787, forwarded by "adb reverse" --> planner on your laptop
                                                                |-- calls --> validator 127.0.0.1:8788
                                                                |-- PostgreSQL over TLS (verify-full) --> NEW KLSEL
```

GeoLock Hub uses the existing NEW KLSEL Supabase project (`ppwmdsyoesvhgmqiaoxa`), which has
already been configured with the reduced Kuala Lumpur and Selangor road network (205,524 nodes and
454,178 edges). The Planner and Validator run locally on a Windows laptop and connect to this
existing backend. No additional Supabase database or road network setup is required.

## 4. Project Structure

```text
README.md                    this guide
MF.md                        methodology and feature summary
frontend/geolock_hub_app/    Flutter app
backend/routing/             planner + validator workers (Windows), offline tests
ai hub ranking/              AI hub-ranking model, training code and the FastAPI service (api/)
supabase/
  README.md                         optional: building an independent database
  GeoLock_Hub_Complete_Setup.sql    one file that builds the whole current database
  road_network/                     OSM road-network build, import and graph-freeze tools
  migrations/                       historical change records (not the install procedure)
  tests/                            current SQL and offline regression tests
experiments/                 E1–E4 (frozen evidence: code, inputs, raw results, provenance)
benchmark dataset/           frozen benchmark dataset and generator (input to E1–E4)
baseline implementation/     the seven baselines used by E1–E4
public dataset/              public inputs (NGO list, district population)
```

---

<a name="running-planner-and-validator-on-another-windows-laptop"></a>

## 5. Getting Started — Windows and Android

This guide runs GeoLock Hub on a Windows laptop with an Android phone, using the **existing** NEW
KLSEL Supabase project (`ppwmdsyoesvhgmqiaoxa`). Its database, road graph, roles, authentication
and storage are already set up. You do **not** create a Supabase project, run any SQL (including
`ALTER ROLE`), import a road network, apply migrations or change Supabase settings, and you don't
install a PostgreSQL server: only the client libraries are needed. (Building an independent
backend is optional and described in [`supabase/README.md`](supabase/README.md).)

### 5.1 What you need

| Software | Version | Notes |
| --- | --- | --- |
| Windows + PowerShell | Windows 10 or 11, 64-bit | Windows PowerShell 5.1 (built in) is enough |
| Python | **3.12, 64-bit** | From python.org, with the `py` launcher option ticked |
| PostgreSQL client (libpq) | **exactly 17.11** | EDB installer for PostgreSQL 17.11: select only **Command Line Tools** (no server). Install to the default `C:\Program Files\PostgreSQL\17`. The workers load `C:\Program Files\PostgreSQL\17\bin\libpq.dll` and refuse any other version, including a newer 17.x. |
| Flutter | **3.44.9** (Dart 3.12.2) | Download 3.44.9 from the Flutter SDK archive and add its `bin` folder to `PATH`. Don't install the latest stable: Flutter 3.50.2 needs a newer Gradle than the project's Gradle 9.1.0, and the build failed. |
| Android SDK + phone | Platform-Tools (`adb`); a USB data cable | Install the SDK with Android Studio (default location `%LOCALAPPDATA%\Android\Sdk`), run `flutter doctor --android-licenses`, and check that `flutter doctor` shows the Android toolchain as OK |
| Git | any | Only if you clone; downloading the ZIP also works |
| Network | | Port 5432 to `*.pooler.supabase.com` must not be blocked (some campus networks block it) |

Check the versions (any folder):
```powershell
py -3.12 -c "import sys, struct; print(sys.version.split()[0], struct.calcsize('P')*8, 'bit')"   # 3.12.x 64 bit
& 'C:\Program Files\PostgreSQL\17\bin\psql.exe' --version                                          # psql (PostgreSQL) 17.11
flutter --version                                                                                  # Flutter 3.44.9, Dart 3.12.2
$adb = Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
& $adb version
```

**Credentials: `moderator-credentials.txt`.** The project owner supplies this file privately,
alongside this guide. Never commit it or share its values in chats or screenshots, and never type
them into a command line. The table says where and when each value is entered:

| Value from `moderator-credentials.txt` | Where you enter it | Step |
| --- | --- | --- |
| Session pooler host (`….pooler.supabase.com`) | First prompt of `Save-WorkerConfig.ps1` | 3 |
| `geolock_graph_login` password | `Save-WorkerConfig.ps1`; hidden prompts of the planner connection check, the graph download and the planner start | 3, 4, 5, 8 |
| `geolock_planner_login` password | `Save-WorkerConfig.ps1`; hidden prompts of the planner connection check, the graph download and the planner start | 3, 4, 5, 8 |
| `geolock_validator_login` password | `Save-WorkerConfig.ps1`; hidden prompts of the validator connection check and the validator start | 3, 4, 8 |
| Supabase publishable key (`sb_publishable_…`) | `Save-WorkerConfig.ps1`, and `frontend\geolock_hub_app\klsel-config.json` | 3, 6 |
| Google Maps Android API key | `frontend\geolock_hub_app\android\local.properties` as `google.maps.apiKey` | 7 |
| NGO demonstration email and password | Sign-in screen of the app (route planning) | 12 |
| Donor and Hub demonstration accounts | Sign-in screen of the app, to try the donor and hub features | 12 |

The three database passwords are typed only into hidden PowerShell prompts; they are never saved
in a configuration file or entered into the app. The publishable key is entered at the hidden
prompt of `Save-WorkerConfig.ps1` (which stores it in the encrypted worker profile) and saved in
`klsel-config.json`; the Google Maps key is saved only in `local.properties`. The
Supabase CA certificate is not in the credentials file: it is bundled in the repository
(`backend\routing\certificates\prod-ca-2021.crt`), so press **Enter** at its prompt.

**Security rules**
- Never use a `service_role` or `sb_secret_` key in the app or the worker setup.
- Never copy `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL` (encrypted worker profiles) to another
  computer; each laptop runs its own setup.
- Always pass `-Environment KLSEL` to the routing scripts; without it they use the retired DEV
  project. Don't pass `-GraphId`: KLSEL accepts only its own frozen graph.

### 5.2 First-time setup (once per laptop)

#### Step 1. Download or clone the repository

```powershell
cd $HOME\Downloads
git clone https://github.com/356Lqyu/FYP-GeoLock_Hub.git FYP-GeoLock_Hub
```
- Until `main-test` is merged into `main`, clone the latest version with
  `git clone -b main-test https://github.com/356Lqyu/FYP-GeoLock_Hub.git FYP-GeoLock_Hub` instead.
- Without Git: download the ZIP from GitHub, extract it into `Downloads`, and rename the extracted
  folder (for example `FYP-GeoLock_Hub-main`) to `FYP-GeoLock_Hub`.

The **repository root** is now `$HOME\Downloads\FYP-GeoLock_Hub`. If you put it somewhere else,
use that path in every `cd` below.

<a name="open-a-project-window"></a>

**Open a project window.** Windows blocks PowerShell scripts by default. In **every new PowerShell
window** that runs the project scripts (steps 2–5 and 8), first run:
```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass     # this window only
cd $HOME\Downloads\FYP-GeoLock_Hub                             # repository root
```

#### Step 2. Create the Python environment (repository root)

```powershell
py -3.12 -m venv .venv-stage8
& .\.venv-stage8\Scripts\python.exe -m pip install -r .\backend\routing\requirements.txt
& .\.venv-stage8\Scripts\python.exe -c "import ortools, psycopg; print(ortools.__version__, psycopg.__version__)"
# expected: 9.15.6755 3.3.6
```
The folder must be called `.venv-stage8` and sit in the repository root. The versions are pinned;
don't upgrade them.

#### Step 3. Save the worker configuration (repository root)

```powershell
.\backend\routing\windows\Save-WorkerConfig.ps1 -Environment KLSEL
```
Answer the prompts in this order, using `moderator-credentials.txt`:
1. the Session pooler host name only (no `postgresql://`, user, port or password);
2. **Enter** to use the bundled CA certificate (the script prints the path and SHA-256 it uses);
3. the `geolock_graph_login`, `geolock_planner_login` and `geolock_validator_login` passwords
   (hidden, one prompt each);
4. the `sb_publishable_…` key (hidden; any other key format is rejected).

The script makes no database connection. It writes encrypted profiles and a password-free
`pg_service.conf` to `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL` and refuses to overwrite them. The
workers don't read the passwords back from the profiles: each asks for its passwords every time
it starts. To redo this step (for example after moving the repository folder), delete only those
three files and run it again:
```powershell
$dir = Join-Path $env:LOCALAPPDATA 'GeoLockHubRoutingKLSEL'
Remove-Item -LiteralPath (Join-Path $dir 'planner.clixml'), (Join-Path $dir 'validator.clixml'), (Join-Path $dir 'pg_service.conf')
```

#### Step 4. Check the setup (repository root)

Offline preflight (no database connection). It prints a JSON report that must show
`"status": "PASS"`:
```powershell
.\backend\routing\windows\Test-LocalRoutingSetup.ps1 -Environment KLSEL
```
Read-only database checks (TLS `verify-full`; nothing is written in the database and no server
starts). The validator check asks for the validator password; the planner check asks for the
planner password, then the graph password.
```powershell
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode validator -CheckConnection
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -CheckConnection
```
Each check passes when it prints `Read-only runtime evidence: …\result.json` with no error. A
failure stops with `Worker exited unsuccessfully; no credentials are printed.` To see the result of
the latest check:
```powershell
$last = Get-ChildItem .\results\worker-runtime-connections -Directory | Sort-Object Name | Select-Object -Last 1
(Get-Content -Raw (Join-Path $last.FullName 'result.json') | ConvertFrom-Json).status     # PASS
```

<a name="first-graph-download-what-to-expect"></a>

#### Step 5. Download the road graph (repository root)

```powershell
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -WarmGraph -ApprovalRef 'SETUP-MODERATOR-2026-12-10'
```
- It asks for the graph password, then the planner password.
- This read-only operation copies the frozen graph (205,524 nodes, 454,178 edges) into
  `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL\state\graphs`. It starts no server and changes nothing in
  the database.
- The first download can take a long time and prints nothing after the password prompts until it
  finishes. Keep the window open, don't press Ctrl+C, and don't start a second `-WarmGraph` or the
  planner meanwhile.
- While it runs, the cache is a `.partial` file: that means "not finished yet", not failure. An
  interrupted download starts again from the beginning next time.
- Success prints `graph_export_cached` as `true` with `node_count` 205524 and `edge_count` 454178.
  Later planner starts reuse the verified cache.
- `-ApprovalRef` is a free-text label of your choice; you may change the example. It is not a
  password and grants nothing, but `-WarmGraph` and `-Activate` refuse to run without one.

Optional, read-only progress check from another window:
```powershell
Get-ChildItem "$env:LOCALAPPDATA\GeoLockHubRoutingKLSEL\state\graphs" -File |
    Select-Object Name,
        @{Name='SizeMB';Expression={[math]::Round($_.Length / 1MB, 2)}},
        LastWriteTime
```

<a name="10-configure-and-install-the-app"></a>

#### Step 6. Create the app configuration (app folder)

```powershell
cd $HOME\Downloads\FYP-GeoLock_Hub\frontend\geolock_hub_app
Copy-Item klsel-config.example.json klsel-config.json      # git-ignored
notepad klsel-config.json
```
- Replace `sb_publishable_REPLACE_WITH_NEW_PROJECT_PUBLISHABLE_KEY` with the publishable key from
  `moderator-credentials.txt`, keeping the quotes. Save the file.
- Don't change the other three values. `GEOLOCK_ROUTING_API_URL` stays `http://127.0.0.1:8787`:
  the debug app accepts only a loopback planner address, and a release build requires HTTPS, so
  always use a **debug** build.

The two configuration files are different:
- `klsel-config.json`: the Supabase URL, the publishable key and the planner URL;
- `android\local.properties` (step 7): the Android SDK paths and the Google Maps key.

<a name="google-maps-key-for-the-android-app"></a>

#### Step 7. Add the Google Maps key (app folder)

`flutter pub get` creates `android\local.properties` (git-ignored) with the `flutter.sdk` and
`sdk.dir` lines. Keep those lines and add the authorised key from `moderator-credentials.txt` as a
new line:
```powershell
flutter pub get
notepad android\local.properties
```
```text
google.maps.apiKey=YOUR_AUTHORIZED_GOOGLE_MAPS_API_KEY
```
Check that it is set without printing it:
```powershell
$m = Select-String -LiteralPath 'android\local.properties' -Pattern '^\s*google\.maps\.apiKey\s*=\s*(\S+)' | Select-Object -First 1
if ($m) { "google.maps.apiKey is set ($($m.Matches[0].Groups[1].Value.Length) characters)" } else { 'google.maps.apiKey is missing or empty' }
```
The key is only needed to display Google Maps; route planning and validation work without it. The
key is built into the Android app, so after adding or changing it, stop the app and run
`flutter run` again (hot reload or hot restart is not enough).

### 5.3 Every time you run the app

#### Step 8. Start the validator and the planner (repository root)

Open two new PowerShell windows, [prepare each as a project window](#open-a-project-window), and
keep both open. Start the validator first. Each worker asks for its passwords, then logs in with
each database login before serving; if a login fails it prints `DATABASE_VERIFICATION_FAILED` and
stops.
```powershell
# Window 1 - validator (asks for the geolock_validator_login password)
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode validator -Activate -ApprovalRef 'DEMO-MODERATOR-2026-12-10'
```
```powershell
# Window 2 - planner (asks for the geolock_graph_login password, then the geolock_planner_login password)
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -Activate -ApprovalRef 'DEMO-MODERATOR-2026-12-10'
```
When ready, each window prints a JSON line with `ACTIVE` and keeps running. Never start a second
planner or validator on the same laptop; the ports are taken.

#### Step 9. Check both workers (any folder)

In a third PowerShell window:
```powershell
Invoke-RestMethod http://127.0.0.1:8788/health      # validator
Invoke-RestMethod http://127.0.0.1:8787/health      # planner
```
Both must show `status : ACTIVE`, `project_ref : ppwmdsyoesvhgmqiaoxa` and
`database_verified_at_start : True`. `ACTIVE` means the service is enabled and its logins worked;
it does not mean that a particular route is feasible.

#### Step 10. Connect the phone (app folder)

On the phone, enable Developer options and **USB debugging**, connect a data cable and accept the
"Allow USB debugging" prompt. Then, in the third window:
```powershell
cd $HOME\Downloads\FYP-GeoLock_Hub\frontend\geolock_hub_app
$adb = Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
& $adb devices -l                                   # lists your phone's device ID, e.g. R58N123ABC
```
Replace `REPLACE_WITH_DEVICE_ID` with that ID (keep the quotes), then run:
```powershell
$serial = 'REPLACE_WITH_DEVICE_ID'
& $adb -s $serial reverse tcp:8787 tcp:8787         # phone 127.0.0.1:8787 -> laptop planner
& $adb -s $serial reverse --list                    # must list tcp:8787 tcp:8787
```
Run `adb reverse` again whenever the phone reconnects, restarts or is unplugged. Only port 8787
needs forwarding; the phone never calls the validator. Wireless debugging also works with
`adb reverse` but has not been tested with this project; see
[`backend/routing/README.md`](backend/routing/README.md#wireless-debugging).

#### Step 11. Launch the app (app folder)

In the same window as step 10 (it uses `$serial`):
```powershell
flutter run --debug -d $serial --dart-define-from-file=klsel-config.json
```
The first build can take several minutes. The app then opens on the phone.

#### Step 12. Sign in and generate a route

Sign in with the NGO demonstration account from `moderator-credentials.txt`, then follow
[How to Use GeoLock Hub](#6-how-to-use-geolock-hub). To check the planner from the phone first,
open the routes page, then **Route support** > **Check connection**; it must report the planner
for project `ppwmdsyoesvhgmqiaoxa`. Use the Donor and Hub accounts to try their features.

#### Step 13. When you are done

- Stop the app with `q` in the `flutter run` window, and each worker with **Ctrl+C** in its window.
- Next time, start again at step 8 (steps 1–7 are not repeated).
- To remove the laptop setup, delete `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL` (this also removes the
  graph cache), and tell the project owner you've finished.

---

## 6. How to Use GeoLock Hub

| Role | Main tasks in the app |
| --- | --- |
| Donor | Create a donation with items and photos. Small donations are booked at a community hub, chosen from the list of feasible hubs; larger ones wait for an NGO to collect from home. |
| Hub administrator | Receive drop-offs and publish batches of 3–5 items as one listing. |
| NGO | Set a verified operating location, register vehicles, claim eligible listings, and plan, start and complete collection routes. |

**Generating a route (NGO).** The NGO account must:
- be an active NGO with a **verified operating location** (set it in the app; it is snapped to a road);
- have **at least one available vehicle** with no route in progress (**NGO vehicles** > **Register
  vehicle**, turn on **Available for planning**, and make sure the depot shows as verified);
- hold **confirmed claims**: claim 2–4 eligible listings (listings appear only within 20 km by road;
  each claim has a 6-hour lease);
- work **within pickup hours**. Household pickup hours depend on the routing policy active in the
  database: 09:00–18:00 Malaysia time under policy v3, 09:00–21:00 under policy v4. The routes page
  shows the hours that apply. Community hubs use their own opening hours.

Then:
1. Press **Generate Route**. The planner builds a snapshot, a road-distance matrix and three
   candidate routes (FCFS, Nearest Neighbour, CP-SAT); the validator independently checks the CP-SAT
   proposal; the app shows the proposal and the method comparison. This writes planning records
   only; nothing is dispatched.
2. Open the proposal to review the ordered stops, the map and the planned times.
3. **Start Route** writes live data: it authorises and dispatches the route in one database
   transaction (`authorize_and_start_my_route`). Use it only when you really mean to run the route.

The planner handles one request at a time ("Planning is busy", HTTP 429). Use one NGO account per
person. Details on several laptops and phones are in
[`backend/routing/README.md`](backend/routing/README.md#several-laptops-and-phones).

---

## 7. Experiments and Research

The four experiments use the frozen benchmark in `benchmark dataset/dataset/`. Each experiment
folder has a README with step-by-step commands; start with [`experiments/README.md`](experiments/README.md).

| | Question | Official evidence |
| --- | --- | --- |
| [E1](experiments/e1/README.md) | AI hub ranking vs Nearest-Hub and Random Hub | [`experiments/e1/experiment_result/`](experiments/e1/experiment_result/summary.md) |
| [E2](experiments/e2/README.md) | Protected claim with lease recovery vs two claim baselines | run `0a6773e88bcc4fefa2b5dfdbd2c1b7b7` in `experiments/e2/experiment_result/results/latest/` |
| [E3](experiments/e3/README.md) | Community hub aggregation vs direct household pickup | [`experiments/e3/experiment_result/`](experiments/e3/experiment_result/summary.md) |
| [E4](experiments/e4/README.md) | OR-Tools CP-SAT routing vs Nearest-Next and FCFS | run `ac0a37ac5be0479da31a52f8b4012294` in `experiments/e4/experiment_result/` |

The experiment folders are frozen evidence: do not edit their code, inputs, results, manifests or
`published_provenance/`.

**Automated tests** (none connects to the live database unless its README says so):

| Area | Command or location |
| --- | --- |
| Routing planner and validator | `& .\.venv-stage8\Scripts\python.exe -B -m unittest discover -s backend/routing/tests -t . -v` (repository root) |
| Claim, recovery and lifecycle contracts | `python -m unittest` on the `*_contract_test.py` files in `supabase/tests/` |
| SQL tests | `supabase/tests/` (local disposable PostgreSQL; see [`supabase/tests/README.md`](supabase/tests/README.md)) |
| Flutter | `flutter analyze` and `flutter test` in `frontend/geolock_hub_app` |
| E2 and E4 published results | `run_e2.py --verify-latest` and `run_e4.py --verify-active` (see each experiment README) |

---

## 8. Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| Flutter build fails with a Gradle version error | Use Flutter **3.44.9** (Dart 3.12.2); newer releases such as 3.50.2 need a newer Gradle than the project's 9.1.0 |
| "running scripts is disabled on this system" | Run `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass` in that window ([project window](#open-a-project-window)) |
| `py -3.12` not found, or preflight fails `dependency_versions` | Install Python 3.12 64-bit, recreate `.venv-stage8` and reinstall `requirements.txt` (step 2) |
| `Stage 8 Python environment not found.` | `.venv-stage8` is missing or not in the repository root (step 2) |
| Preflight fails `native_libpq_no_connection` | The PostgreSQL client is missing, not exactly 17.11, or not in `C:\Program Files\PostgreSQL\17` |
| A connection check prints `Worker exited unsuccessfully` | Wrong password, or port 5432 blocked on your network; the latest `result.json` (step 4) names the failure |
| `-WarmGraph` shows nothing for a long time | Expected for the first download; leave it running (step 5) |
| `/health` doesn't answer or isn't `ACTIVE` | A worker isn't running, failed its login check (`DATABASE_VERIFICATION_FAILED`: wrong password) or was started without `-Environment KLSEL`; check its window (steps 8–9) |
| App: "could not connect to the planner" | `adb reverse` is missing (step 10) or the planner window was closed |
| App: the Google Map is blank, but routes still generate | The Maps key is missing, or the app wasn't rebuilt after adding it (step 7). If the key is set, the owner must check the Google Cloud settings |

More causes and fixes (TLS errors, CA certificate, profiles, `-ApprovalRef`, Google Cloud key
settings) are in the [routing troubleshooting guide](backend/routing/README.md#troubleshooting).

---

## 9. Additional Documentation

| Document | Contents |
| --- | --- |
| [`backend/routing/README.md`](backend/routing/README.md) | How routing works, the algorithms, a quick restart for an existing setup, environment rules, CA certificate check, detailed troubleshooting, wireless debugging, several laptops, offline tests |
| [`supabase/README.md`](supabase/README.md) | Optional: building an independent database, migrations, pickup-hour policy rollout, setup-SQL verification |
| [`supabase/road_network/README.md`](supabase/road_network/README.md) | Building, importing and freezing the road network |
| [`ai hub ranking/README.md`](ai%20hub%20ranking/README.md), [`ai hub ranking/api/README.md`](ai%20hub%20ranking/api/README.md) | Model training and evaluation; the ranking API and running it locally |
| [`experiments/README.md`](experiments/README.md) | Overview of experiments E1–E4 |
| [MF.md](MF.md) | Methodology and feature summary |
