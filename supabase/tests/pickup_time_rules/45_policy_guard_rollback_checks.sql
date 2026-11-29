\set ON_ERROR_STOP 1
BEGIN;
SET request.jwt.claim.sub = '99999999-0000-4000-8000-000000000001';
SET request.jwt.claim.role = 'authenticated';
DO $t$ BEGIN
  ASSERT (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc WHERE oid='public.begin_my_routing_snapshot(uuid,uuid,uuid[])'::regprocedure)='cf8f19836bd466eb657de0eeca029557';
  ASSERT has_function_privilege('authenticated','public.begin_my_routing_snapshot(uuid,uuid,uuid[])','EXECUTE');
  ASSERT (public.begin_my_routing_snapshot(gen_random_uuid(),'e2b7532f-e3b9-4107-948e-f20f08355b04',NULL)->>'policy_id')='e2b7532f-e3b9-4107-948e-f20f08355b04';
  RAISE NOTICE 'PASS GR1 guard rollback restored the original body and grants; any stored policy is accepted again';
END $t$;
ROLLBACK;
