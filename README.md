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
   For a new project, choose your own passwords and keep them out of Git. (For the existing
   NEW KLSEL demonstration project, the moderator gets them from `moderator-credentials.txt`.)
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
- Flutter **3.44.9** (Dart 3.12.2), the verified version, the Android SDK and a physical Android
  phone with USB debugging.
- The Google Maps key in `frontend/geolock_hub_app/android/local.properties` as
  `google.maps.apiKey=...` (see [Google Maps key for the Android app](#google-maps-key-for-the-android-app)).
  Never commit this file.

1. Create the app configuration, once. Copy `klsel-config.example.json` to `klsel-config.json`
   in `frontend/geolock_hub_app/`. Then fill in the NEW KLSEL **publishable** key from `moderator-credentials.txt`.
   - `klsel-config.json` is git-ignored.
   - Never use a secret or service-role key.
   - `GEOLOCK_ROUTING_API_URL` stays `http://127.0.0.1:8787`.
2. Build and run:
   ```powershell
   Set-Location .\frontend\geolock_hub_app
   flutter pub get
   $adb = Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
   & $adb devices -l
   $device = 'REPLACE_WITH_DEVICE_ID'                   # the id shown by 'adb devices -l'
   & $adb -s $device reverse tcp:8787 tcp:8787         # planner on the laptop
   flutter run --debug -d $device --dart-define-from-file=klsel-config.json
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
To set up the planner and validator on a different Windows laptop and phone, follow
[Running Planner and Validator on Another Windows Laptop](#running-planner-and-validator-on-another-windows-laptop).

### Household pickup hours

Which routing policy is active depends on the database. `GeoLock_Hub_Complete_Setup.sql`
installs v3 as the active policy (household pickups 09:00–18:00 MYT). v4 becomes active only
after the household pickup migration below has been applied. The app shows the household hours
of the active policy next to claimed household pickups on the routes page.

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

**Setup, once per laptop** (passwords and publishable key: `moderator-credentials.txt`; details in the laptop guide below):
```powershell
Set-Location 'C:\path\to\FYP-GeoLock_Hub'   # replace with the folder that contains this README
py -3.12 -m venv .venv-stage8            # skip if it already exists
& .\.venv-stage8\Scripts\python.exe -m pip install -r .\backend\routing\requirements.txt
.\backend\routing\windows\Save-WorkerConfig.ps1 -Environment KLSEL
.\backend\routing\windows\Test-LocalRoutingSetup.ps1 -Environment KLSEL
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode validator -CheckConnection   # read-only
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -CheckConnection     # read-only
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -WarmGraph -ApprovalRef '<approved reference>'   # graph cache, starts no server
```
- `Save-WorkerConfig.ps1` writes profiles and a password-free `pg_service.conf` to
  `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL`, which is outside Git. It refuses to overwrite an
  existing profile.
- The native connection requires libpq 17.11 at `C:\Program Files\PostgreSQL\17\bin\libpq.dll`.

**Start, every time (each command in its own terminal; keep both open):**
```powershell
# Terminal 1 – validator
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode validator -Activate -ApprovalRef '<approved reference>'
# Terminal 2 – planner
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -Activate -ApprovalRef '<approved reference>'
# Terminal 3 – health: both must report ACTIVE, project_ref ppwmdsyoesvhgmqiaoxa and database_verified_at_start True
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

## Running Planner and Validator on Another Windows Laptop

> **Verification status (updated 9 Dec 2026).**
> - **Verified on Windows:**
>   - the offline preflight;
>   - the PowerShell syntax checks;
>   - the routing, contract and Flutter test suites;
>   - the bundled CA certificate;
>   - live **read-only** `-CheckConnection` checks for all three database logins (TLS 1.3, `verify-full`).
> - **Re-checked on Windows on 9 Dec 2026, after the repository cleanup:** PowerShell syntax,
>   the KLSEL offline preflight, 401 routing tests, 73 contract tests, Flutter (922 passed,
>   4 skipped), and the E2 and E4 published-result checks.
> - **End-to-end test on a teammate's Windows laptop (9 Dec 2026), following this guide:**
>   - Python 3.12.4, PostgreSQL client/libpq 17.11 and the pinned routing packages installed;
>   - the KLSEL offline preflight and all three `-CheckConnection` checks passed;
>   - the complete frozen graph downloaded (205,524 nodes, 454,178 edges);
>   - both workers started with `-Activate` and reported `ACTIVE`;
>   - the Flutter app (Flutter 3.44.9, Dart 3.12.2) ran on a USB-connected Android phone through
>     `adb reverse`, and a route was generated successfully. Google Maps displayed once the key
>     was added to `android/local.properties` (step 10).
> - **Not yet tested:**
>   - Start Route and running the route on that laptop (only route generation was tested);
>   - wireless debugging;
>   - two laptops at the same time.

This section is for someone who has never used the project before, for example a fellow
student or the FYP moderator. It sets up the route **planner** (port 8787) and the independent
**validator** (port 8788) on your own Windows laptop. It then connects your Android phone so that
the GeoLock Hub app can generate a route.

You do **not** need access to the Supabase Dashboard. Everything you need comes from this
README plus [`moderator-credentials.txt`](moderator-credentials.txt) in the repository root (step 1).

**How the pieces connect**
```text
Android phone (GeoLock Hub app, debug build)
   |  http://127.0.0.1:8787, forwarded to your laptop by "adb reverse" (USB or wireless debugging)
   v
Your laptop: planner 127.0.0.1:8787  --calls-->  validator 127.0.0.1:8788
   |  PostgreSQL over TLS (sslmode=verify-full), Session pooler port 5432
   v
Supabase project NEW KLSEL (ppwmdsyoesvhgmqiaoxa)
```
Both workers listen only on `127.0.0.1` (your own laptop). The phone reaches the planner only
through `adb reverse`. The validator is called by the planner, never by the phone.

### 1. Credentials and keys you need

| Item | Secret? | Notes |
| --- | --- | --- |
| Password of `geolock_graph_login` | **Secret** | In `moderator-credentials.txt`. Planner, reads the frozen road graph. Type it only into the hidden prompts. |
| Password of `geolock_planner_login` | **Secret** | In `moderator-credentials.txt`. Planner, routing snapshots and candidates. |
| Password of `geolock_validator_login` | **Secret** | In `moderator-credentials.txt`. Validator, rechecks the planner's proposal. |
| NEW KLSEL publishable key `sb_publishable_…` | Not secret (it is built into the app) | In `moderator-credentials.txt`, with the project reference. Used by the app config and by the planner to check NGO sign-ins. **Never** accept a `service_role` or `sb_secret_` key. |
| Supabase CA certificate | Not secret (public CA certificate) | **Already in the repository** at `backend/routing/certificates/prod-ca-2021.crt` (step 4). Nothing to send. |
| NGO, Donor and Hub demonstration accounts (email + password) | **Secret** | In `moderator-credentials.txt`. Step 13 lists what the NGO account needs. |
| The repository | No | Clone URL, or a ZIP of the project. |
| Google Maps Android key (`google.maps.apiKey`) | Restricted key, do not publish | Provided separately by the project owner. Needed to display Google Maps in the app; route planning and validation run in the backend and work without it. See step 10. |

These values are already fixed in the code and need nothing from you:

| Value | Where it is set |
| --- | --- |
| Project ref `ppwmdsyoesvhgmqiaoxa`, URL `https://ppwmdsyoesvhgmqiaoxa.supabase.co` | `backend/routing/environment.py`, `frontend/geolock_hub_app/klsel-config.example.json` |
| Session pooler host `aws-1-ap-northeast-1.pooler.supabase.com`, port `5432`, database `postgres` | You type the host once (step 5); port and database are fixed in the scripts |
| Login user names `geolock_graph_login.ppwmdsyoesvhgmqiaoxa` and so on | `Start-Worker.ps1` builds them; you never type them |
| Frozen road graph `19c44bd2-8871-4eca-bf6b-4262f1bf766d` | `Save-WorkerConfig.ps1` and `Start-Worker.ps1` (KLSEL) |
| Ports 8787 (planner) and 8788 (validator) | The worker code |

**Keep private:** don't copy the passwords from `moderator-credentials.txt` into commands, other
files, screenshots or chats; never use a `service_role` or `sb_secret_` key; and never share
anything in `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL`. That folder holds profiles encrypted for your Windows
account only; never copy it to another computer. Each laptop runs its own setup.

### 2. Install the software

| Software | Version | Notes |
| --- | --- | --- |
| Windows | 10 or 11, 64-bit | PowerShell 5.1 (built in) is enough |
| Python | **3.12, 64-bit** | From python.org. Keep the "py launcher" option ticked. |
| PostgreSQL client | **exactly 17.11** | EDB Windows installer for PostgreSQL 17.11. The **Command Line Tools** component is enough; the server is not needed. Install to the default `C:\Program Files\PostgreSQL\17`. The workers load `C:\Program Files\PostgreSQL\17\bin\libpq.dll` and refuse any other version, including a newer 17.x. |
| Git | any | To clone the repository |
| Flutter SDK + Android SDK | **Flutter 3.44.9** (Dart 3.12.2) | The verified version. Don't simply install the latest stable: Flutter 3.50.2 needs a newer Gradle than the project's Gradle 9.1.0, and the build failed. `flutter doctor` must show Android toolchain OK. The Android SDK includes Platform-Tools (`adb`). |
| Internet | | Port 5432 to `*.pooler.supabase.com` must not be blocked. Some campus or office networks block it. |

Check the versions in PowerShell:
```powershell
py -3.12 -c "import sys, struct; print(sys.version.split()[0], struct.calcsize('P')*8, 'bit')"   # 3.12.x 64 bit
& 'C:\Program Files\PostgreSQL\17\bin\psql.exe' --version                                          # psql (PostgreSQL) 17.11
git --version
flutter --version                                                                                  # Flutter 3.44.9, Dart 3.12.2
$adb = Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
& $adb version
```

If PowerShell refuses to run the project scripts ("running scripts is disabled"), allow them for
the current window only:
```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

### 3. Get the code and create the Python environment

```powershell
cd $HOME\Downloads
$repoUrl = 'https://github.com/356Lqyu/FYP-GeoLock_Hub.git'   # or the URL the owner gives you
git clone $repoUrl FYP-GeoLock_Hub                           # or unzip the project ZIP here instead
cd .\FYP-GeoLock_Hub                                # every command below runs from this folder
py -3.12 -m venv .venv-stage8
& .\.venv-stage8\Scripts\python.exe -m pip install -r .\backend\routing\requirements.txt
& .\.venv-stage8\Scripts\python.exe -c "import ortools, psycopg; print(ortools.__version__, psycopg.__version__)"
# expected: 9.15.6755 3.3.6
```
The folder must be called `.venv-stage8` and sit in the repository root, because
`Start-Worker.ps1` looks for exactly that path. `requirements.txt` pins exact versions; do not
upgrade them.

Optional, no credentials needed: run the offline planner and validator tests.
```powershell
$env:PYTHONDONTWRITEBYTECODE = "1"
& .\.venv-stage8\Scripts\python.exe -B -m unittest discover -s backend/routing/tests -t . -v
```

### 4. The CA certificate (bundled)

The workers use `sslmode=verify-full`. They check that the server certificate is signed by the
Supabase CA **and** that it belongs to the Session pooler host name. TLS verification can't be
turned off.

The public CA certificate is part of the repository:
`backend\routing\certificates\prod-ca-2021.crt`. In step 5, press **Enter** at the CA prompt to
use it. It is found relative to the script, so it works wherever you cloned the repository.

| Field | Value |
| --- | --- |
| Subject and issuer (self-signed root) | `C=US, ST=Delware, L=New Castle, O=Supabase Inc, CN=Supabase Root 2021 CA` (Supabase's own spelling of "Delware") |
| Valid | 28 Apr 2021 to 26 Apr 2031 |
| Type | CA:TRUE (critical), key usage Certificate Sign and CRL Sign, RSA 2048-bit |
| Certificate SHA-256 fingerprint | `80:70:25:AD:50:D4:ED:21:9D:2C:9C:7D:29:9C:00:4F:82:4E:B0:0C:F7:F6:5A:FE:F6:07:D0:7B:72:E6:CA:FA` |
| File SHA-256 (`Get-FileHash`) | `700723581420DD1AC98FD7E9AC529F0EF210EADCAF87FC868A3AD7D114C2F3B7` |

Check your copy (from the repository folder):
```powershell
$ca = (Resolve-Path .\backend\routing\certificates\prod-ca-2021.crt).Path
(Get-FileHash -LiteralPath $ca -Algorithm SHA256).Hash     # 700723581420DD1AC98FD7E9AC529F0EF210EADCAF87FC868A3AD7D114C2F3B7
$c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $ca
$c.Subject; $c.NotAfter
```
If the hash is different, don't use the file: ask the owner.

The file holds only the public certificate, with no key or password. `.gitattributes` keeps its
bytes exact on every checkout, so the hash stays the same on Windows. To use a different CA file
instead, type its full path at the prompt.

### 5. Save the worker configuration (once per laptop)

```powershell
.\backend\routing\windows\Save-WorkerConfig.ps1 -Environment KLSEL
```
**Always pass `-Environment KLSEL`.** Without it the scripts use the retired DEV project.

The script asks, in this order:

| Prompt | What to enter |
| --- | --- |
| `Paste ONLY the host from NEW (KL/Selangor) Connect > Session pooler` | `aws-1-ap-northeast-1.pooler.supabase.com` (only the host name: no `postgresql://`, user, port or password) |
| `NEW (KL/Selangor) database CA certificate full path, or Enter for the bundled <path>` | Press **Enter** to use the bundled certificate (step 4), or type the full path of another CA file. The script then prints the path and SHA-256 it will use; compare it with step 4. |
| `Password set with password geolock_graph_login` | Graph password (hidden) |
| `Password set with password geolock_planner_login` | Planner password (hidden) |
| `Password set with password geolock_validator_login` | Validator password (hidden) |
| The publishable-key prompt | The `sb_publishable_…` key from `moderator-credentials.txt` (hidden). Any other format is rejected. |

What it writes, all outside Git in `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL\`:
- `planner.clixml` and `validator.clixml`: Windows DPAPI-encrypted, readable only by your Windows account on this PC;
- a password-free `pg_service.conf` with the host, port, user name, `sslmode=verify-full` and the full path of the CA file;
- a random internal token that the planner uses to call your validator.

It makes no database connection. It refuses to overwrite existing files.

To redo it, for example after moving the repository folder, delete only these three files and run the
script again. Keep the `state` folder, which holds the graph cache and request journals:
```powershell
$dir = Join-Path $env:LOCALAPPDATA 'GeoLockHubRoutingKLSEL'
Remove-Item -LiteralPath (Join-Path $dir 'planner.clixml'), (Join-Path $dir 'validator.clixml'), (Join-Path $dir 'pg_service.conf')
```

**About passwords.** The encrypted profiles keep a copy of the passwords, but the workers don't
read them from there today. Each worker asks for the passwords it needs, in its own window, every
time it starts (step 8). The prompts look like `geolock_planner_login password (native console;
hidden):`.

### 6. Offline preflight (no database connection)

```powershell
.\backend\routing\windows\Test-LocalRoutingSetup.ps1 -Environment KLSEL
```
It checks:
- Python 3.12, OR-Tools 9.15.6755 and psycopg 3.3.6;
- the native libpq 17.11 at the exact path;
- your `pg_service.conf`, and that the CA file exists;
- two isolated worker start-ups with service disabled, on temporary ports.

Expected: `"status": "PASS"`.

**A PASS does not prove** that the passwords are right, that TLS works with your certificate,
that your network allows port 5432, or that a route can be generated. Step 7 is the first real
database check.

### 7. Live read-only connection checks, then the first graph download

```powershell
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode validator -CheckConnection
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner   -CheckConnection
```
- **The validator check** asks for the `geolock_validator_login` password.
- **The planner check** asks for `geolock_planner_login`, then `geolock_graph_login`.
- **What they do:** each opens real TLS connections with full certificate and host-name verification, and runs read-only catalog checks. They print a JSON report and end with `"status": "PASS"`. They write nothing and start no server.

Then, the first time only on each laptop, download and verify the frozen road graph:
```powershell
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -WarmGraph -ApprovalRef 'SETUP-<your-name>-<date>'
```
This reads the graph `19c44bd2-…` (about 205,000 nodes and 454,000 edges) into
`%LOCALAPPDATA%\GeoLockHubRoutingKLSEL\state\graphs`. It is read-only, starts no server, and can
take a long time (see below). The cache only accepts that exact graph and its recorded digest.

#### First graph download: what to expect

- **It can take a long time.** The graph is read from the database in pages of up to 10,000
  nodes and 10,000 edges (205,524 nodes and 454,178 edges in total). How long it takes depends on
  the database and your network; there is no fixed duration.
- **No progress is printed.** After the password prompts, the window stays silent until the
  download finishes. This is expected.
- **Don't interrupt it.** Keep the PowerShell window open, don't press Ctrl+C, and don't start a
  second `-WarmGraph` (or the planner) until it has finished.
- **The `.partial` file.** While downloading, the cache is written to
  `19c44bd2-8871-4eca-bf6b-4262f1bf766d.partial` in
  `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL\state\graphs`. It means the download is not complete yet,
  not that it failed. An interrupted download is not resumed: the next `-WarmGraph` starts again
  from the first page and overwrites the `.partial` file.
- **Success** prints `graph_export_cached` as `true`, with `node_count` 205524 and `edge_count`
  454178. The `.partial` file is then renamed to `19c44bd2-8871-4eca-bf6b-4262f1bf766d.jsonl`, with
  a matching `.sha256` seal next to it.
- **No database changes.** The download uses read-only database sessions to read the frozen
  graph. It writes only to the local cache folder.
- **Later runs reuse the cache.** The worker re-checks the file against its SHA-256 seal, reads one
  page from the database to confirm the frozen graph is unchanged, and loads the rest from disk.

Optional, read-only progress check from another PowerShell window (the `.partial` file grows as
pages arrive):
```powershell
Get-ChildItem "$env:LOCALAPPDATA\GeoLockHubRoutingKLSEL\state\graphs" -File |
    Select-Object Name,
        @{Name='SizeMB';Expression={[math]::Round($_.Length / 1MB, 2)}},
        LastWriteTime
```

**What `-ApprovalRef` is.** A free-text label of your choice, for example
`MODERATOR-TEST-2026-12-10`. `-WarmGraph` and `-Activate` refuse to run without one, and the
worker refuses to serve if it is empty, so that every activation is deliberate and traceable.
- It is **not** a password and grants nothing.
- Access is controlled only by the database logins.

### 8. Start the validator and the planner (two PowerShell windows)

Open two PowerShell windows in the repository folder and keep both open. Start the validator
first:
```powershell
# Window 1 - validator (asks for the geolock_validator_login password)
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode validator -Activate -ApprovalRef 'DEMO-<your-name>-<date>'
```
```powershell
# Window 2 - planner (asks for the geolock_planner_login and geolock_graph_login passwords)
.\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -Activate -ApprovalRef 'DEMO-<your-name>-<date>'
```
- **Startup check:** before serving, each worker verifies its database logins. If that fails, it prints `DATABASE_VERIFICATION_FAILED` and does not serve.
- **Stopping:** press **Ctrl+C** in that worker's window. To restart, run the same command again: validator first, then planner.
- **One of each:** never start a second planner or validator on the same laptop; the ports are taken.

### 9. Check both workers

In a third PowerShell window:
```powershell
Invoke-RestMethod http://127.0.0.1:8788/health      # validator
Invoke-RestMethod http://127.0.0.1:8787/health      # planner
```
Both must show `status : ACTIVE`, `project_ref : ppwmdsyoesvhgmqiaoxa` and
`database_verified_at_start : True`. ACTIVE means the service is enabled and its logins worked at
start. It does not mean that any particular route is feasible.

### 10. Configure and install the app

```powershell
cd .\frontend\geolock_hub_app
Copy-Item klsel-config.example.json klsel-config.json      # git-ignored
notepad klsel-config.json
```
- Replace `sb_publishable_REPLACE_WITH_NEW_PROJECT_PUBLISHABLE_KEY` with the publishable key from `moderator-credentials.txt`.
- Leave `GEOLOCK_ROUTING_API_URL` as `http://127.0.0.1:8787`. The debug app only accepts a
  loopback planner address (`127.0.0.1`, `localhost`, `10.0.2.2`). A release build requires
  HTTPS, so use a **debug** build.
- `klsel-config.json` holds only the app's Supabase URL, publishable key and planner URL. The
  Google Maps key goes in a different file, `android\local.properties` (below).

```powershell
flutter pub get
```

#### Google Maps key for the Android app

`android\local.properties` holds Android-local build settings. Flutter writes `flutter.sdk` and
`sdk.dir` lines into it; **keep those lines**. The file is git-ignored; never commit it.

The project owner provides the authorised Google Maps API key separately. The Android build reads
it from `google.maps.apiKey` and passes it to the app manifest. Without it the map stays blank,
but route planning and validation still work, because they run in the backend.

1. Open the file (from `frontend\geolock_hub_app`):
   ```powershell
   notepad android\local.properties
   ```
2. Add one line, keeping the existing lines, and save:
   ```text
   google.maps.apiKey=YOUR_AUTHORIZED_GOOGLE_MAPS_API_KEY
   ```
3. Check that the key is set without printing it:
   ```powershell
   $m = Select-String -LiteralPath 'android\local.properties' -Pattern '^\s*google\.maps\.apiKey\s*=\s*(\S+)' | Select-Object -First 1
   if ($m) { "google.maps.apiKey is set ($($m.Matches[0].Groups[1].Value.Length) characters)" } else { 'google.maps.apiKey is missing or empty' }
   ```
4. If the app is already running, stop it (press `q` in the `flutter run` window) and run
   `flutter run` again. The key is built into the Android manifest, so hot reload or hot restart
   doesn't apply a new or changed key.

### 11. Connect the phone

**USB (tested setup):**
1. On the phone, enable Developer options, then **USB debugging**.
2. Connect a data cable and accept the "Allow USB debugging" prompt.
3. Run:
```powershell
$adb = Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
& $adb devices -l                                   # shows the serial, e.g. R58N123ABC
$serial = 'REPLACE_WITH_SERIAL'                     # paste your phone's serial between the quotes
& $adb -s $serial reverse tcp:8787 tcp:8787         # phone 127.0.0.1:8787 -> laptop planner
& $adb -s $serial reverse --list                    # must list tcp:8787 tcp:8787
flutter run --debug -d $serial --dart-define-from-file=klsel-config.json
```

**Wireless debugging (optional, Android 11+, not tested with this project).** `adb reverse`
works over adb's wireless connection too. Phone and laptop must be on the same network.
1. On the phone: Developer options > **Wireless debugging** > **Pair device with pairing code**.
2. Then run:
```powershell
$pairAddress  = '192.168.1.23:37011'   # replace: IP and port shown under "Pair device with pairing code"
$debugAddress = '192.168.1.23:41235'   # replace: IP and port shown on the Wireless debugging screen
& $adb pair $pairAddress                # enter the 6-digit code shown on the phone
& $adb connect $debugAddress
& $adb -s $debugAddress reverse tcp:8787 tcp:8787
```
Repeat `adb connect` and `adb reverse` whenever Wireless debugging restarts; the debug port
changes.

Run `adb reverse` again after the phone reconnects, restarts or is unplugged. Only port 8787
needs forwarding.

### 12. Check the connection from the phone

In the app, sign in with the NGO demonstration account from `moderator-credentials.txt`. Open the routes page, then **Route support** >
**Check connection**. It must report that the planner is running for project
`ppwmdsyoesvhgmqiaoxa`. The app refuses a planner that reports a different project.

### 13. Generate a route

The NGO account must:
- be an active NGO with a **verified operating location**: set it in the app; it is snapped to a road;
- have **at least one available vehicle** with no route already in progress. In the app, open **NGO vehicles** > **Register vehicle**, turn on **Available for planning**, and make sure the depot shows as verified (**Check depot again** if not).
- hold **confirmed claims**. Claim 2–4 eligible listings; listings appear only within 20 km by road. Each claim gets a 6-hour lease.
- work **within pickup hours**. Household pickup hours depend on the active routing policy: 09:00–21:00
  Malaysia time under v4, 09:00–18:00 under v3 (see section 4). The routes page shows the hours that
  apply. Community hubs use their own opening hours.

Then:
1. Press **Generate Route**.
   - The planner builds a snapshot, a road-distance matrix and three candidate routes (FCFS, Nearest Neighbour, CP-SAT).
   - The validator independently checks the CP-SAT proposal.
   - The app shows the proposal and the method comparison.
   - This writes planning records only. Nothing is authorised or dispatched.
2. Open the proposal to see the ordered stops, the map and the planned times.
3. **Start Route** writes live data: it authorises and dispatches the route in the database.
   Use it only when you really mean to run the route.

### 14. Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `py -3.12` not found / preflight fails `dependency_versions` | Install Python 3.12 64-bit, recreate `.venv-stage8`, reinstall `requirements.txt` |
| `Stage 8 Python environment not found.` | The venv is missing or not named `.venv-stage8` in the repository root (step 3) |
| Preflight fails `native_libpq_no_connection` | PostgreSQL client missing, not exactly 17.11, or not in `C:\Program Files\PostgreSQL\17` |
| `Run Save-WorkerConfig.ps1 -Environment KLSEL first.` | No profile for this Windows user. Do step 5 (logged in as the same Windows user). |
| `Encrypted profiles already exist…` / `pg_service.conf already exists…` | Setup already done. To redo it, delete the three files listed in step 5. |
| `Invalid Supabase session-pooler host.` | Enter only `aws-1-ap-northeast-1.pooler.supabase.com` |
| `CA certificate file not found.` / `APPROVED_CA_MISSING` | The CA path saved in step 5 no longer exists. This happens if you moved, renamed or deleted the repository folder, since the bundled certificate's full path is saved. Redo step 5 from the new location. |
| TLS errors such as `certificate verify failed` or `does not match host name` | Wrong CA file (compare the fingerprint, step 4) or wrong host. Never switch off verification. |
| Connection timeout at step 7 | Port 5432 is blocked on your network; try another network |
| `password authentication failed` / `DATABASE_VERIFICATION_FAILED` | Wrong password for that login, or the owner changed it. The output never prints the password. |
| `Activation requires an explicit approved change reference.` | Add `-ApprovalRef '<label>'` |
| Planner reports `ENVIRONMENT_GRAPH_ID_MISMATCH` or a cache error | You used a different environment or `-GraphId`. Always use `-Environment KLSEL` without `-GraphId`. |
| `/health` does not answer | The worker is not running or stopped; check its window |
| Port already in use | A worker is already running. Use it; don't start another. |
| App: "could not connect to the planner" | `adb reverse` is missing (step 11), or the planner window was closed |
| App: planner belongs to another project | A worker was started without `-Environment KLSEL`, or the app runs without `klsel-config.json` |
| "Planning is busy. Retry the same request." (HTTP 429) | The planner handles one request at a time. Wait, then use Route support > Check request status. |
| "No feasible pickup route" / Generate Route unavailable | No confirmed claim, outside pickup hours, lease too short, or no free vehicle. This is correct behaviour. |
| "Saved route request expired" | More than 5 minutes passed; generate again |
| App: the Google Map is blank or grey, but routes still generate | Check, in order: the key is missing or empty in `android\local.properties`, or the app wasn't rebuilt after adding it (step 10); the Maps SDK for Android isn't enabled in the key's Google Cloud project; the key's API restrictions don't allow the Maps SDK for Android; its Android-app restriction doesn't list package `com.example.geolock_hub_app` with the SHA-1 of the certificate you build with (debug builds are signed with your own debug keystore, so the SHA-1 differs per laptop; `.\gradlew.bat signingReport` in `android` shows it); billing isn't enabled for that Google Cloud project. Ask the owner to change the key's settings; don't publish the key. |

### 15. Several laptops, phones and NGO accounts

What the code supports:
- **Each laptop is independent.** It has its own encrypted profile, request journal, graph cache and its own planner and validator on `127.0.0.1`. Nothing is shared between laptops except the database.
- **Each phone talks to one laptop's planner**, through that laptop's `adb reverse`. One laptop can serve several phones one after another.
- **Each planner handles one request at a time.** Overlapping requests from two phones get "Planning is busy" (HTTP 429).
- **NGO isolation is in the database.** Every NGO signs in with its own account. The planner checks the NGO's sign-in token, and the database decides what each NGO may see and authorise. Start Route rechecks leases, time windows, capacity and the vehicle's state in one transaction, so a stale or conflicting proposal is rejected rather than dispatched.

Limits:
- **Shared logins.** All laptops use the same three database logins. Each login allows at most **5** simultaneous connections in total. Connections are opened per call and closed again, so a few laptops are fine, but many simultaneous requests can hit that limit.
- **No per-person logins.** The workers accept only these three login names; they are fixed in the code. Giving each person a separate, revocable login would need both a code change and new database roles. Changing a password locks out everyone who uses it until they receive the new one.
- **Not tested together.** Running several laptops at the same time against the live project has not been tested. Use one NGO account per person and one route generation at a time per NGO.

### 16. When you are done

- **Stop both workers:** press Ctrl+C in each window.
- **Remove your saved setup:** delete `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL`. This also removes the graph cache.
- **Tell the owner you've finished,** so they can change the worker passwords if needed.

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
or `published_provenance/`. The historical research-preservation files that used to be in `docs/`
are no longer in the working tree; see the 2026-12-09 maintenance note in section 9.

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
- **2026-12-09: root `docs/` removed.** Its 10 files were historical research-preservation
  material: the Phase A routing evidence (`research-preservation/phase-a-routing.zip`,
  `PHASE_A_ROUTING.md`, `stage8/phase-b-phase-a-preservation.json`), the historical E4 run
  `7f5ddab6c0f94b20adffc878d3a97217` (`research-preservation/e4/`), the Stage B reports
  (`stage8/2026-10-24-phase-b-offline-routing.md`, `stage8/stage-b3/REPORT.md`), one historical SQL
  proposal (`stage8/stage-b2/forward-migrations/`) and `historical-planning-recovery.md`.
  They are kept in Git history and in an external archive with SHA-256 manifests; restore any of
  them with `git show b759e646:docs/<path>`. No application, worker, database, E1–E4 run or
  verification command uses them. Two historical research checks read them and now stop with a
  missing-file error unless `docs/` is restored from `b759e646` in a separate checkout:
  `check_phase_a()` in `experiments/routing_research/algorithms/benchmark.py` (it already reported
  `PHASE_A_CHANGED` before the removal) and the E4 snapshot guard test in
  `experiments/routing_research/algorithms/tests/test_reproducibility.py`.
  `backend/routing/tests/fixtures/stage8_dev/docs/` is a separate test fixture and is unchanged.
- **2026-12-09: `e2_sync.zip` removed.** It held a superseded development-stage E2 run
  (10 Nov 2026, local PostgreSQL 16.15). Nothing used it; the official E2 result is run
  `0a6773e88bcc4fefa2b5dfdbd2c1b7b7` in `experiments/e2/`. The ZIP remains in Git history (`b759e646`).
- **2026-12-09: unused experiment folders removed.** `experiments/geofence/` and `experiments/atomic_claim/`
  held preliminary October 2026 claim, geofence and lease-recovery scripts and results against the old DEV
  project; they no longer match the current database functions and are superseded by E2. They are kept in
  Git history (`17604544`) and in an external archive with SHA-256 manifests. `experiments/repro_inputs/`
  was a byte-identical copy of `benchmark dataset/dataset/`; it was removed together with the only files
  that used it (`experiments/repro_benchmark.py`, `experiments/legacy_e4_adapter.py`,
  `experiments/test_repro_benchmarks.py`). E1–E4 read `benchmark dataset/dataset/` directly.
  `experiments/routing_research/` is unchanged: E4 imports and fingerprints it.
- The historical DEV environment (`-Environment DEV`) is kept in the worker code but is not used.
