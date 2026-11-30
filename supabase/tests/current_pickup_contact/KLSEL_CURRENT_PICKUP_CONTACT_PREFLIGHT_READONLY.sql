-- READ-ONLY preflight for 20261130130000_current_pickup_contact.sql on NEW KLSEL.
-- Writes nothing; every row must be ok = true.
BEGIN TRANSACTION READ ONLY;
SELECT check_name, ok FROM (VALUES
 ('function not installed yet', to_regprocedure('public.get_my_current_pickup_contact(uuid,uuid)') IS NULL),
 ('coord_location_allowed is the reviewed body', md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.coord_location_allowed(uuid)'::regprocedure),chr(13),''))='87ea11e221d177d8abd03fe254a9ef37'),
 ('is_detached is the reviewed body', md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.is_detached(uuid,uuid)'::regprocedure),chr(13),''))='291ec198df1eb2603b134c09f73ecd01'),
 ('geolock_normalise_phone is the reviewed body', md5(replace((SELECT prosrc FROM pg_proc WHERE oid='public.geolock_normalise_phone(text)'::regprocedure),chr(13),''))='ad5122fc56f762591f962fb37a793dcc'),
 ('14 contact and route columns present', (SELECT count(*) FROM information_schema.columns WHERE
        (table_schema='public' AND table_name='user_profiles' AND column_name IN ('user_id','full_name','phone_number'))
     OR (table_schema='public' AND table_name='community_hubs' AND column_name IN ('hub_id','hub_name','admin_user_id'))
     OR (table_schema='public' AND table_name='donations' AND column_name IN ('donation_id','donor_user_id'))
     OR (table_schema='public' AND table_name='hub_batches' AND column_name IN ('batch_id','hub_id'))
     OR (table_schema='routing_private' AND table_name='deferred_stops' AND column_name IN ('route_id','task_id'))
     OR (table_schema='resolution_private' AND table_name='cases' AND column_name IN ('route_id','status')))=14),
 ('roles anon/authenticated/service_role exist', (SELECT count(*) FROM pg_roles WHERE rolname IN ('anon','authenticated','service_role'))=3)
) c(check_name, ok);
COMMIT;
