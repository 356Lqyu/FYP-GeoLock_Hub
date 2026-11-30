# Current pickup contact (20261130130000)

`public.get_my_current_pickup_contact(p_route uuid, p_task uuid)
 RETURNS TABLE(task_id uuid, source_type text, contact_name text, contact_phone text)`

Owner-scoped, read-only contact for the NGO's current pickup: the donor
(`user_profiles` of `donations.donor_user_id`) for a household pickup, the community hub
(`community_hubs.hub_name` and the hub admin's registered `user_profiles.phone_number`)
for a hub batch. Any refusal raises `PICKUP_CONTACT_UNAVAILABLE`.

| File | Purpose |
|---|---|
| `../../migrations/20261130130000_current_pickup_contact.sql` | migration (guarded; transactional) |
| `20_contact_tests.sql` | T01–T12 authority, privacy and no-write tests |
| `run_contact_tests.sh` | builds a disposable DB, applies the three 30 Nov migrations and this one, runs T01–T12 and M00–M03 (guards, rollback) |
| `KLSEL_CURRENT_PICKUP_CONTACT_PREFLIGHT_READONLY.sql` | read-only checks before deployment |

Rollback: `DROP FUNCTION public.get_my_current_pickup_contact(uuid,uuid);`

The local tests need the disposable PostgreSQL 16 cluster used for the Start Route
end-to-end tests (`/tmp/pgfc`, port 55434, database `e2e`); they are not runnable from a
fresh clone without it.
