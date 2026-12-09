# supabase/migrations (historical records)

These dated SQL files are the change history of the GeoLock Hub database, kept as records.
Every forward migration up to and including `20261203100000_historical_planning_recovery_terminal.sql`
is applied on NEW KLSEL and already included, in its final form, in the consolidated setup file.
The `*.rollback.sql` files are reviewed rollback scripts; NEW KLSEL is in the forward state.

**Do not replay this folder to build a database.** Parts of the deployed schema were created by
a bootstrap package and by reviewed SQL Editor steps that are not in these files. For example,
the hub-admin functions and the per-task lease routing helpers are not defined here.

To build a new database, use [`../GeoLock_Hub_Complete_Setup.sql`](../GeoLock_Hub_Complete_Setup.sql)
as described in [`../README.md`](../README.md).

Comments in some older files refer to `docs/` or `review-only/` paths that are now in the
external archive.
