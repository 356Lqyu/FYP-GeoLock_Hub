-- Disposable database only. Apply the v4 migration and load
-- ../claim_pickup_window/10_fixtures.sql before running this test.
\set ON_ERROR_STOP 1
BEGIN;

DO $policy$
DECLARE
  old_body jsonb; active routing_private.policies%rowtype;
  household jsonb := '{"listing":{"source_type":"DIRECT_DONATION"},"donations":[]}';
  hub jsonb := '{"listing":{"source_type":"HUB_BATCH"},"donations":[],"hub":{"operating_hours":{"tue":[{"open":"17:00","close":"18:00"}]}}}';
  cut timestamptz := '2026-12-01 17:40+08';
BEGIN
  SELECT body INTO STRICT old_body FROM routing_private.policies
   WHERE body->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_1800';
  SELECT * INTO STRICT active FROM routing_private.policies ORDER BY created_at DESC,policy_id DESC LIMIT 1;
  ASSERT active.body->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_2100';
  ASSERT active.digest=routing_private.hash(active.body);
  ASSERT active.body-'policy_version'-'pickup_time_rule' = old_body-'policy_version'-'pickup_time_rule';
  ASSERT active.body->>'direct_service_minutes'='10' AND active.body->>'hub_service_minutes'='15';
  ASSERT active.body->>'dispatch_margin_minutes'='15' AND active.body->>'horizon_minutes'='240';
  ASSERT (SELECT claim_lease_minutes=360 AND geofence_radius_m=20000 FROM public.coordination_config WHERE singleton);
  ASSERT (routing_private.task_window(household,cut,old_body)->>'end')::timestamptz = '2026-12-01 18:00+08';
  ASSERT (routing_private.task_window(household,cut,active.body)->>'end')::timestamptz = '2026-12-01 21:00+08';
  ASSERT (routing_private.task_window(household,cut,old_body-'pickup_time_rule')->>'end')::timestamptz = cut+interval '4 hours';
  ASSERT routing_private.task_window(hub,cut,old_body) = routing_private.task_window(hub,cut,active.body);
  ASSERT NOT has_function_privilege('authenticated','routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric,time)','EXECUTE');
  PERFORM set_config('request.jwt.claim.sub','a0000000-0000-4000-8000-00000000000a',true);
  ASSERT public.get_my_routing_overview()->>'pickup_time_rule' = 'HUB_OPERATING_HOURS_DIRECT_0900_2100';
END $policy$;

DO $claim$
DECLARE
  direct uuid := test_cw.make_direct();
  hub uuid := test_cw.make_batch();
  result jsonb;
BEGIN
  ASSERT test_cw.feasible(direct,'2026-12-01 18:01');
  ASSERT test_cw.feasible(direct,'2026-12-01 20:50');
  ASSERT NOT test_cw.feasible(direct,'2026-12-01 20:50:00.000001');
  ASSERT NOT test_cw.feasible(direct,'2026-12-01 21:00');
  ASSERT NOT test_cw.feasible(direct,'2026-12-02 03:25');
  ASSERT test_cw.feasible(direct,'2026-12-02 03:25:00.000001');
  result := routing_private.claim_pickup_window(direct,'2026-12-01 20:50+08');
  ASSERT (result->>'lease_expires_at')::timestamptz = '2026-12-02 02:50+08';
  ASSERT (result->'pickup_window'->>'end')::timestamptz = '2026-12-01 21:00+08';
  ASSERT NOT test_cw.feasible(test_cw.make_direct(NULL,'2026-12-01 20:55+08'),'2026-12-01 20:50');
  ASSERT NOT test_cw.feasible(test_cw.make_direct(NULL,NULL,'2026-12-01 20:55+08'),'2026-12-01 20:50');
  PERFORM test_cw.set_hours('{"tue":[{"open":"17:00","close":"18:00"}]}');
  ASSERT test_cw.feasible(hub,'2026-12-01 17:45');
  ASSERT NOT test_cw.feasible(hub,'2026-12-01 17:45:01');
  ASSERT NOT test_cw.feasible(hub,'2026-12-01 20:00');
  PERFORM test_cw.set_hours('{"tue":[{"open":"22:00","close":"24:00"}]}');
  ASSERT test_cw.feasible(hub,'2026-12-01 23:45');
  ASSERT NOT test_cw.feasible(hub,'2026-12-01 23:45:01');
END $claim$;

ROLLBACK;
\echo PASS v4 policy compatibility, overview, household claim boundaries, lease limits and registered hub hours
