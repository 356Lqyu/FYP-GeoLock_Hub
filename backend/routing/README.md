# GeoLock Hub Routing Backend

GeoLock Hub generates collection routes for non-governmental organisations
(NGOs) from donation pickups they have claimed. It uses the road network for
Kuala Lumpur, Selangor and Putrajaya, Google OR-Tools CP-SAT to plan routes, and
a separate validator to check the proposed routes before the NGO can start them.

## How It Works

1. The NGO selects **Generate Route** in Flutter. The app asks Supabase to prepare
   a snapshot, which is a record of the data for this planning request.
2. The planner reads that snapshot from Supabase. It includes eligible pickup
   tasks, vehicle information and the NGO's depot.
3. The road network module calculates road distances and travel times between
   the depot and pickup locations.
4. The planner runs the three routing methods on the same input and saves the
   feasible CP-SAT proposal for validation.
5. The independent validator reads the proposal and its inputs from Supabase.
   It checks the route and records the result.
6. Flutter displays the validated proposal for the NGO to review.
7. The NGO selects **Start Route**. Flutter asks Supabase to authorise the
   proposal and start the first pickup in one database transaction.
8. The NGO uses Flutter to record pickups, confirm the return to the depot
   and close the route.

**Generate Route** produces a proposal for review. Dispatch begins only when the
NGO selects **Start Route** and Supabase approves the request.

### Planner and Validator

The planner uses CP-SAT to find routes. The validator runs as a separate process
and reads the saved proposal and original inputs from Supabase. It checks the
stop order, timings, vehicle loads and return to the depot by recalculating the
route details directly. This gives the app an independent check before the
proposal is shown. Supabase handles the decision to authorise and start it.

## Routing Algorithms

All three methods use the same pickup tasks, vehicles and road travel data so
their results can be compared on equal terms.

- **First Come, First Served (FCFS)** considers the oldest pickup task first
  and adds it when it fits the current route.
- **Nearest Neighbour** tries the closest remaining pickup by road distance.
  It adds the closest one that fits the route.
- **OR-Tools CP-SAT** is the proposed method. It considers how to assign pickups
  across vehicles and in what order to visit them. It first aims to serve the
  most eligible pickup tasks. For the same number of tasks, it aims to minimise
  the configured routing cost, which is the total road distance in the current
  system.

Each method accounts for vehicle capacity, pickup time windows, road distance
and travel time, and the maximum duration for each vehicle's depot-to-depot
route. The app uses the checked CP-SAT result as its proposal. FCFS and Nearest
Neighbour provide comparison results.

## Project Structure

```text
backend/routing/
|-- contract.py
|-- environment.py
|-- route_plan.py
|-- snapshot.py
|-- requirements.txt
|-- planner/
|   |-- planning.py
|   |-- baselines.py
|   +-- cp_sat.py
|-- validator/
|   +-- validation.py
|-- road_network/
|   |-- graph_cache.py
|   +-- matrix.py
|-- service/
|   |-- planner_service.py
|   +-- validator_service.py
|-- database/
|   +-- supabase_rpc.py
|-- windows/
|-- diagnostics/
+-- tests/
```

| Folder | Responsibility |
| --- | --- |
| `planner/` | Prepares the routing input and runs the three methods. |
| `validator/` | Checks proposed routes against their original inputs. |
| `road_network/` | Loads the road network and calculates distances and travel times. |
| `service/` | Runs the planner and validator services and returns results to Flutter. |
| `database/` | Connects the workers to Supabase and calls database functions. |
| `windows/` | Provides PowerShell scripts for setup and worker startup. |
| `diagnostics/` | Provides tools for checking worker setup and connections. |
| `tests/` | Contains offline tests and sample routing scenarios. |

| Root file | Responsibility |
| --- | --- |
| `contract.py` | Defines and checks the data that the routing process expects. |
| `environment.py` | Identifies the Supabase project and road network for each environment. |
| `route_plan.py` | Defines the shared representation of routes, stops and results. |
| `snapshot.py` | Converts saved database data into routing inputs and reads saved plans. |
| `requirements.txt` | Lists the pinned Python dependencies for the workers. |

## Technologies Used

- **Python 3.12** runs the planner, validator and offline tests.
- **Google OR-Tools CP-SAT** searches for feasible routes under the routing constraints.
- **Supabase PostgreSQL** stores pickups, vehicles, proposals and route progress.
- **Flutter** lets NGOs generate, review, start and complete collection routes.
- **OpenStreetMap** provides the road data for the KLSEL service area.
- **PowerShell** starts and checks the workers on Windows.

<a name="start-the-planner-and-validator-windows"></a>

## Running the Backend

The complete first-time installation and demonstration guide is in the root
README:
[Getting Started - Windows and Android](../../README.md#5-getting-started--windows-and-android).
It covers the required software, the Python environment `.venv-stage8`, the
worker configuration (`Save-WorkerConfig.ps1`), the offline and read-only
connection checks, the first download of the frozen road graph (`-WarmGraph`),
the Flutter configuration and the Android phone. Complete it once on each
laptop before using the commands below.

**Credentials.** The values come from `moderator-credentials.txt`, which the
project owner supplies privately. The three database passwords
(`geolock_graph_login`, `geolock_planner_login`, `geolock_validator_login`) are
typed only into hidden PowerShell prompts. The `sb_publishable_...` key is
entered once at the hidden prompt of `Save-WorkerConfig.ps1`, which stores it in
the encrypted worker profile, and is saved in the Flutter `klsel-config.json`.
Never use a `service_role` or `sb_secret_` key.

### Quick Start - Existing Setup

For a laptop that has already completed the root README setup. Run every
command from the repository root, start each worker in its own PowerShell
window, and always pass `-Environment KLSEL`. In each new window, first run:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass     # this window only
cd $HOME\Downloads\FYP-GeoLock_Hub                             # your repository root
```

1. Window 1: start the validator first. It asks for the
   `geolock_validator_login` password.

   ```powershell
   .\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode validator -Activate -ApprovalRef 'DEMO-MODERATOR-2026-12-10'
   ```

2. Window 2: start the planner. It asks for the `geolock_graph_login`
   password, then the `geolock_planner_login` password.

   ```powershell
   .\backend\routing\windows\Start-Worker.ps1 -Environment KLSEL -Mode planner -Activate -ApprovalRef 'DEMO-MODERATOR-2026-12-10'
   ```

3. Window 3: check both workers. Each must show `status : ACTIVE`,
   `project_ref : ppwmdsyoesvhgmqiaoxa` and `database_verified_at_start : True`.

   ```powershell
   Invoke-RestMethod http://127.0.0.1:8788/health      # validator
   Invoke-RestMethod http://127.0.0.1:8787/health      # planner
   ```

Stop each worker with **Ctrl+C** in its own window. To use the phone again,
repeat `adb reverse` and `flutter run` (root README steps 10 and 11).

<a name="what-each-switch-does"></a>

### Environment Rules

- `-Environment KLSEL` pins the NEW KLSEL project `ppwmdsyoesvhgmqiaoxa` and its
  frozen road graph `19c44bd2-8871-4eca-bf6b-4262f1bf766d` (snapshot
  `OSM-OPS-20261018-KLSEL`, 205,524 nodes and 454,178 edges), as defined in
  `environment.py`. The graph cache is kept in
  `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL\state\graphs`.
- Always pass `-Environment KLSEL`; the scripts default to the retired DEV
  environment. Do not pass `-GraphId`; KLSEL accepts only its own frozen graph.
- `-ApprovalRef` is a free-text label of your choice. `-WarmGraph` and
  `-Activate` refuse to run without one. It is not a password and grants
  nothing; access is controlled by the database logins.
- Both workers listen only on `127.0.0.1`: the planner on port 8787 and the
  validator on port 8788. The phone reaches the planner through `adb reverse`;
  only the planner calls the validator. Never start a second worker on an
  occupied port.
- Leave `GEOLOCK_ROUTING_API_URL` as `http://127.0.0.1:8787` in
  `klsel-config.json`. Debug builds accept only a loopback planner address.
- `ACTIVE` means the service is enabled and its logins worked at start. It does
  not mean that a particular route is feasible.

<a name="supabase-ca-certificate"></a>

## Supabase CA Certificate

The workers use `sslmode=verify-full`. They check that the server certificate is
signed by the Supabase CA **and** that it belongs to the Session pooler host
name. TLS verification cannot be turned off.

The public CA certificate is part of the repository:
`backend\routing\certificates\prod-ca-2021.crt`. Press **Enter** at the CA
prompt of `Save-WorkerConfig.ps1` to use it. It is found relative to the
script, so it works wherever the repository is cloned. The file holds only the
public certificate, with no key or password. `.gitattributes` keeps its bytes
exact on every checkout, so the hash stays the same on Windows. To use a
different CA file instead, type its full path at the prompt.

| Field | Value |
| --- | --- |
| Subject and issuer (self-signed root) | `C=US, ST=Delware, L=New Castle, O=Supabase Inc, CN=Supabase Root 2021 CA` (Supabase's own spelling of "Delware") |
| Valid | 28 Apr 2021 to 26 Apr 2031 |
| Type | CA:TRUE (critical), key usage Certificate Sign and CRL Sign, RSA 2048-bit |
| Certificate SHA-256 fingerprint | `80:70:25:AD:50:D4:ED:21:9D:2C:9C:7D:29:9C:00:4F:82:4E:B0:0C:F7:F6:5A:FE:F6:07:D0:7B:72:E6:CA:FA` |
| File SHA-256 (`Get-FileHash`) | `700723581420DD1AC98FD7E9AC529F0EF210EADCAF87FC868A3AD7D114C2F3B7` |

Check your copy (from the repository root):

```powershell
$ca = (Resolve-Path .\backend\routing\certificates\prod-ca-2021.crt).Path
(Get-FileHash -LiteralPath $ca -Algorithm SHA256).Hash     # 700723581420DD1AC98FD7E9AC529F0EF210EADCAF87FC868A3AD7D114C2F3B7
$c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $ca
$c.Subject; $c.NotAfter
```

If the hash is different, do not use the file: ask the project owner.

<a name="troubleshooting"></a>

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `py -3.12` not found / preflight fails `dependency_versions` | Install Python 3.12 64-bit, recreate `.venv-stage8`, reinstall `requirements.txt` |
| `Stage 8 Python environment not found.` | The venv is missing or not named `.venv-stage8` in the repository root |
| Preflight fails `native_libpq_no_connection` | PostgreSQL client missing, not exactly 17.11, or not in `C:\Program Files\PostgreSQL\17` |
| `Run Save-WorkerConfig.ps1 -Environment KLSEL first.` | No profile for this Windows user. Run `Save-WorkerConfig.ps1 -Environment KLSEL` (logged in as the same Windows user). |
| `Encrypted profiles already exist...` / `pg_service.conf already exists...` | Setup already done. To redo it, delete `planner.clixml`, `validator.clixml` and `pg_service.conf` in `%LOCALAPPDATA%\GeoLockHubRoutingKLSEL` (keep the `state` folder) and run the script again. |
| `Invalid Supabase session-pooler host.` | Enter only the Session pooler host name (no `postgresql://`, user, port or password) |
| `CA certificate file not found.` / `APPROVED_CA_MISSING` | The CA path saved by `Save-WorkerConfig.ps1` no longer exists. This happens if you moved, renamed or deleted the repository folder, since the bundled certificate's full path is saved. Redo the configuration from the new location. |
| TLS errors such as `certificate verify failed` or `does not match host name` | Wrong CA file (compare the fingerprint above) or wrong host. Never switch off verification. |
| Connection timeout in `-CheckConnection` | Port 5432 is blocked on your network; try another network |
| `password authentication failed` / `DATABASE_VERIFICATION_FAILED` | Wrong password for that login, or the owner changed it. The output never prints the password. |
| `Activation requires an explicit approved change reference.` | Add `-ApprovalRef '<label>'` |
| Planner reports `ENVIRONMENT_GRAPH_ID_MISMATCH` or a cache error | You used a different environment or `-GraphId`. Always use `-Environment KLSEL` without `-GraphId`. |
| `/health` does not answer | The worker is not running or stopped; check its window |
| Port already in use | A worker is already running. Use it; do not start another. |
| App: "could not connect to the planner" | `adb reverse` is missing, or the planner window was closed |
| App: planner belongs to another project | A worker was started without `-Environment KLSEL`, or the app runs without `klsel-config.json` |
| "Planning is busy. Retry the same request." (HTTP 429) | The planner handles one request at a time. Wait, then use Route support > Check request status. |
| "No feasible pickup route" / Generate Route unavailable | No confirmed claim, outside pickup hours, lease too short, or no free vehicle. This is correct behaviour. |
| "Saved route request expired" | More than 5 minutes passed; generate again |
| App: the Google Map is blank or grey, but routes still generate | Check, in order: the key is missing or empty in `android\local.properties`, or the app was not rebuilt after adding it; the Maps SDK for Android is not enabled in the key's Google Cloud project; the key's API restrictions do not allow the Maps SDK for Android; its Android-app restriction does not list package `com.example.geolock_hub_app` with the SHA-1 of the certificate you build with (debug builds are signed with your own debug keystore, so the SHA-1 differs per laptop; `.\gradlew.bat signingReport` in `android` shows it); billing is not enabled for that Google Cloud project. Ask the owner to change the key's settings; do not publish the key. |

<a name="wireless-debugging"></a>

## Wireless Debugging (optional, not tested)

USB debugging is the tested setup. On Android 11 or later, `adb reverse` also
works over adb's wireless connection; this has not been tested with this
project. Phone and laptop must be on the same network.

1. On the phone: Developer options > **Wireless debugging** > **Pair device
   with pairing code**.
2. Then run:

   ```powershell
   $adb = Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
   $pairAddress  = '192.168.1.23:37011'   # replace: IP and port shown under "Pair device with pairing code"
   $debugAddress = '192.168.1.23:41235'   # replace: IP and port shown on the Wireless debugging screen
   & $adb pair $pairAddress                # enter the 6-digit code shown on the phone
   & $adb connect $debugAddress
   & $adb -s $debugAddress reverse tcp:8787 tcp:8787
   ```

Repeat `adb connect` and `adb reverse` whenever Wireless debugging restarts;
the debug port changes.

<a name="several-laptops-and-phones"></a>

## Several Laptops and Phones

What the code supports:

- **Each laptop is independent.** It has its own encrypted profile, request
  journal, graph cache and its own planner and validator on `127.0.0.1`.
  Nothing is shared between laptops except the database.
- **Each phone talks to one laptop's planner**, through that laptop's
  `adb reverse`. One laptop can serve several phones one after another.
- **Each planner handles one request at a time.** Overlapping requests from two
  phones get "Planning is busy" (HTTP 429).
- **NGO isolation is in the database.** Every NGO signs in with its own
  account. The planner checks the NGO's sign-in token, and the database decides
  what each NGO may see and authorise. Start Route rechecks leases, time
  windows, capacity and the vehicle's state in one transaction, so a stale or
  conflicting proposal is rejected rather than dispatched.

Limits:

- **Shared logins.** All laptops use the same three database logins. Each login
  allows at most **5** simultaneous connections in total. Connections are
  opened per call and closed again, so a few laptops are fine, but many
  simultaneous requests can hit that limit.
- **No per-person logins.** The workers accept only these three login names;
  they are fixed in the code. Giving each person a separate, revocable login
  would need both a code change and new database roles. Changing a password
  locks out everyone who uses it until they receive the new one.
- **Not tested together.** Running several laptops at the same time against
  the live project has not been tested. Use one NGO account per person and one
  route generation at a time per NGO.

<a name="synthetic-fixtures"></a>

## Testing

Run the offline suite from the repository root.

```powershell
$env:PYTHONDONTWRITEBYTECODE = "1"
& .\.venv-stage8\Scripts\python.exe -B -m unittest discover -s backend/routing/tests -t . -v
```

The suite uses synthetic sample scenarios (`tests/fixtures/`) and simulated
service responses to check road
distances and times, planning constraints, independent validation, and worker
behaviour. It runs without a live Supabase connection.


