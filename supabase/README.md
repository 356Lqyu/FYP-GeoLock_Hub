# Supabase database (optional: independent backend deployment)

> **OPTIONAL. Not needed for the moderator demonstration.** The GeoLock Hub demonstration uses the
> existing Supabase project **NEW KLSEL** (`ppwmdsyoesvhgmqiaoxa`), which is already fully set up.
> To run the app against it, follow [Getting Started](../README.md#5-getting-started--windows-and-android)
> in the root README. This page is only for someone who wants to build an **independent** GeoLock
> Hub database in a new Supabase project.

Folder contents:

| Path | Purpose |
| --- | --- |
| [`GeoLock_Hub_Complete_Setup.sql`](GeoLock_Hub_Complete_Setup.sql) | One file that builds the whole current database |
| [`road_network/`](road_network/README.md) | OSM road-network build, import and graph-freeze tools |
| [`migrations/`](migrations/README.md) | Historical change records (not the install procedure) |
| [`tests/`](tests/README.md) | Current SQL and offline regression tests |

## 1. Fresh installation (new Supabase project)

Run these steps in order. They need the project owner (`postgres`) role.

1. **Create the database objects.** Open the SQL Editor and run
   [`GeoLock_Hub_Complete_Setup.sql`](GeoLock_Hub_Complete_Setup.sql) once.
   - It runs as a single transaction.
   - It refuses to run if GeoLock objects already exist.
   - It creates the extensions, the eight application roles (with no passwords), all
     tables, functions, triggers, RLS policies and grants.
   - It also creates the storage bucket and its policies, the four `pg_cron` jobs, the seed
     configuration, 7 donation categories and routing policies v1–v4. v4 (household pickups
     09:00–21:00 MYT) is the active policy, as on NEW KLSEL.
   - It already contains every migration up to `20261203100000`; do not replay
     `migrations/` afterwards.
2. **Set the login-role passwords.** In the SQL Editor:
   ```sql
   ALTER ROLE geolock_graph_login PASSWORD '<secret>';
   ALTER ROLE geolock_planner_login PASSWORD '<secret>';
   ALTER ROLE geolock_validator_login PASSWORD '<secret>';
   ALTER ROLE geolock_resolution_operator_login PASSWORD '<secret>';
   ```
   Choose your own passwords for a new project and keep them out of Git.
3. **Import the road network and freeze the routing graph.** Follow
   [`road_network/README.md`](road_network/README.md):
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
   - The publishable API key, which goes in the Flutter config
     (`frontend/geolock_hub_app/klsel-config.json`).

A new project also needs its own project reference, frozen graph and worker environment in the
routing and app configuration; the workers and the app are pinned to NEW KLSEL
(`backend/routing/environment.py`, `frontend/geolock_hub_app/klsel-config.example.json`).

## 2. Migrations

`migrations/` keeps the dated change history and the reviewed incremental changes.
**Do not replay it to build a new database.** It does not contain the full schema; use the
setup file. See [`migrations/README.md`](migrations/README.md).

## 3. Household pickup-hour policy (v3 and v4)

The active routing policy is the newest row in `routing_private.policies`. On NEW KLSEL that is
**v4** (household pickups 09:00–21:00 MYT, policy `0716ee28-8e69-414c-a49d-f4b47c24912d`,
created 30 Nov 2026 by the household pickup migration below; verified read-only on
10 Dec 2026). `GeoLock_Hub_Complete_Setup.sql` installs v1–v4 with v4 active, and its final
check stops the installation if v4 is not the newest policy. The app shows the household hours
of the active policy next to claimed household pickups on the routes page.

Routing policy v4 allows Direct Household Pickup from **09:00 to 21:00 MYT**.
The full 10-minute service must fit, so 20:50 is the latest possible service
start. Travel, donor availability, listing expiry or the lease can require an
earlier start. Community Hub Collection continues to use each hub's registered
hours and 15-minute service time. The six-hour claim lease and the 15-minute
dispatch margin still apply.

Rollout and rollback notes (already applied on NEW KLSEL and in the setup file):
for an approved rollout, update both workers before applying the
[household pickup migration](migrations/20261130140000_household_pickup_2100.sql).
New claims and snapshots then use v4. Existing snapshots and routes use their
captured policy, so v3 retains 18:00 and v1/v2 keep their original behavior.
Flutter reads the active rule from the routing overview. If v4 has been used
and activation needs to be reversed, publish a new active policy using v3
settings and keep support for both rules so v4 snapshots remain readable.

## 4. Consolidated setup SQL: verification and limits

`GeoLock_Hub_Complete_Setup.sql` reflects NEW KLSEL as of **10 December 2026**: the original
2026-11-29 reconstruction plus the final definitions of the 12 later forward migrations
(`20261130100000` to `20261203100000`), copied read-only from the live catalog. The migration
files were not concatenated: each has its own `BEGIN`/`COMMIT` and live-state checks.

- **Catalog equivalence (verified 2026-12-10, read-only).** Compared with NEW KLSEL object by
  object: 284/284 functions (body, arguments, result, security, volatility and settings),
  552 columns, 339 constraints, 55 triggers (including one `ENABLE ALWAYS`), 21 RLS policies
  and RLS flags on 70 tables, function, table and column grants, roles and memberships,
  storage bucket, 4 cron jobs, seed configuration and routing policies v1–v4 (same digests),
  plus 35 indexes. Intentional differences: the unbound claim-eligibility radius function
  (step 4 above) and `handover_private.config.activated_at`, which is set to the install time.
- **Test build (2026-12-10).** The complete file builds without errors on a disposable local
  PostgreSQL 16 database with stand-ins for the Supabase `auth`/`storage` schemas, `cron`,
  and PostGIS types, refuses a second run, and the built catalog matches NEW KLSEL as above.
  The stand-in build skips the PostGIS type modifiers and the two GiST indexes.
- **Not yet tested:** a real fresh installation on PostgreSQL 17 with PostGIS, pgRouting and
  pg_cron (a new Supabase project). Run it on a disposable PostgreSQL 17 or Supabase
  environment before relying on it for a new production project.
- **Not in the file.** Auth settings, API keys, login passwords, worker profiles, storage
  objects (photos) and operational data. Real records are deliberately excluded.

## 5. SQL tests

| Area | Location |
| --- | --- |
| Pickup-time rules (policies v3 and v4), policy guard, item photos | `tests/pickup_time_rules/`, `tests/every_item_photo/`, `tests/item_level_donation_photos/` (local disposable PostgreSQL; see each README) |
| SQL vs Python pickup-time parity | `python supabase/tests/pickup_time_rules/parity_check.py <db> backend/routing/tests/pickup_time_rule_cases.json` |
| Claim, recovery and lifecycle contracts | `python -m unittest` on the `*_contract_test.py` files in `tests/` |

See [`tests/README.md`](tests/README.md). Tests never connect to the live database unless their
README says so explicitly.
