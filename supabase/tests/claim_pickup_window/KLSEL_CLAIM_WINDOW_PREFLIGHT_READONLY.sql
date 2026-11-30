-- READ-ONLY preflight for 20261130100000_claim_pickup_window.sql on NEW KLSEL.
-- Writes nothing. Every row should say ok = true before the migration is considered.
BEGIN TRANSACTION READ ONLY;
SELECT check_name, ok FROM (VALUES
 ('claim_listing body is the reviewed one (CR removed)',
  md5(replace((SELECT prosrc FROM pg_proc WHERE oid='public.claim_listing(uuid,uuid)'::regprocedure),chr(13),''))='c8d324772b12c843fba231e7ea733914'),
 ('task_window body is the reviewed one',
  md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.task_window(jsonb,timestamptz,jsonb)'::regprocedure),chr(13),''))='3caefd2ac7388808a3f02cd43c0d3f8a'),
 ('permitted_pickup_interval body is the reviewed one',
  md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric)'::regprocedure),chr(13),''))='86afa79a0168b3bfda18fe01121ff410'),
 ('routing policy v3 is the active (newest) policy',
  (SELECT body->>'pickup_time_rule' FROM routing_private.policies ORDER BY created_at DESC,policy_id LIMIT 1)='HUB_OPERATING_HOURS_DIRECT_0900_1800'),
 ('claim lease is 360 minutes',
  (SELECT claim_lease_minutes FROM public.coordination_config WHERE singleton)=360),
 ('claim_pickup_window not installed yet',
  to_regprocedure('routing_private.claim_pickup_window(uuid,timestamptz)') IS NULL),
 ('claim_listing grants: authenticated and service_role only',
  has_function_privilege('authenticated','public.claim_listing(uuid,uuid)','EXECUTE')
  AND NOT has_function_privilege('anon','public.claim_listing(uuid,uuid)','EXECUTE'))
) c(check_name, ok);
COMMIT;
