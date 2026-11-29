# supabase/migrations (historical records)

These dated SQL files are the change history of the GeoLock Hub database, kept as records.
The last eight (`20261118120000` to `20261129110000`) are the reviewed incremental changes most
recently applied to NEW KLSEL. They are already included in the consolidated setup file.

**Do not replay this folder to build a database.** Parts of the deployed schema were created by
a bootstrap package and by reviewed SQL Editor steps that are not in these files. For example,
the hub-admin functions and the per-task lease routing helpers are not defined here.

To build a new database, use [`../GeoLock_Hub_Complete_Setup.sql`](../GeoLock_Hub_Complete_Setup.sql)
as described in the root README, section 2.

Comments in some older files refer to `docs/` or `review-only/` paths that are now in the
external archive.
