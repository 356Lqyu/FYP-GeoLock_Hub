-- Local-only tests for 20261129110000_routing_policy_guard.sql. Rolled back at the end.
\set ON_ERROR_STOP 1
BEGIN;
SET request.jwt.claim.sub = '99999999-0000-4000-8000-000000000001';
SET request.jwt.claim.role = 'authenticated';
CREATE TEMP TABLE pg_pass(n serial, name text);
DO $t$
DECLARE v2 uuid := 'e2b7532f-e3b9-4107-948e-f20f08355b04'; v1 uuid; v3 uuid; s jsonb; pre uuid; code text;
BEGIN
  SELECT policy_id INTO v3 FROM routing_private.policies WHERE body ? 'pickup_time_rule';
  SELECT policy_id INTO v1 FROM routing_private.policies WHERE NOT body ? 'lease_admission' ORDER BY created_at LIMIT 1;
  SELECT pre_guard_v2_snapshot INTO pre FROM public.pt_guard_evidence;
  ASSERT (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc WHERE oid='public.begin_my_routing_snapshot(uuid,uuid,uuid[])'::regprocedure)='0a52d0f20237a7e0ab41bf813a436b60';
  ASSERT has_function_privilege('authenticated','public.begin_my_routing_snapshot(uuid,uuid,uuid[])','EXECUTE');
  ASSERT NOT has_function_privilege('anon','public.begin_my_routing_snapshot(uuid,uuid,uuid[])','EXECUTE');
  INSERT INTO pg_pass(name) VALUES ('G01 body as reviewed; authenticated may execute, anon may not');
  -- the active policy is exactly what the app is given
  ASSERT (public.get_my_routing_overview()->>'policy_id')::uuid = v3;
  INSERT INTO pg_pass(name) VALUES ('G02 get_my_routing_overview returns policy v3 (the active policy)');
  -- new requests with older policies are refused by the guard; NULL/unknown ids already fail
  -- earlier with the existing 'query returned no rows' error (no snapshot either way)
  FOREACH code IN ARRAY ARRAY['v2','v1','null','unknown'] LOOP
    BEGIN
      PERFORM public.begin_my_routing_snapshot(gen_random_uuid(),
        CASE code WHEN 'v2' THEN v2 WHEN 'v1' THEN v1 WHEN 'null' THEN NULL ELSE gen_random_uuid() END, NULL);
      RAISE EXCEPTION 'GUARD_TEST_ACCEPTED_%', code;
    EXCEPTION WHEN OTHERS THEN
      IF code IN ('v2','v1') THEN ASSERT SQLERRM='ROUTING_POLICY_SUPERSEDED', code||': '||SQLERRM;
      ELSE ASSERT SQLERRM IN ('ROUTING_POLICY_SUPERSEDED','query returned no rows'), SQLERRM; END IF;
    END;
  END LOOP;
  ASSERT NOT EXISTS(SELECT 1 FROM routing_private.snapshots s WHERE s.ngo_id='99999999-0000-4000-8000-000000000001' AND s.policy_id<>v2 AND s.policy_id<>v3);
  INSERT INTO pg_pass(name) VALUES ('G03 new request with v2, v1, NULL or unknown policy refused; nothing stored');
  -- a request made before the guard (v2) still replays to the same stored snapshot
  s := public.begin_my_routing_snapshot('99999999-0000-4000-8000-0000000000a2',v2,NULL);
  ASSERT (s->>'snapshot_id')::uuid = pre AND (s->>'policy_id')::uuid = v2, s::text;
  INSERT INTO pg_pass(name) VALUES ('G04 pre-guard v2 request replays its stored v2 snapshot unchanged');
  -- replay with a different policy is still the existing REQUEST_CONFLICT, not the guard
  BEGIN PERFORM public.begin_my_routing_snapshot('99999999-0000-4000-8000-0000000000a2',v3,NULL); RAISE EXCEPTION 'GUARD_TEST_CONFLICT_ACCEPTED';
  EXCEPTION WHEN OTHERS THEN ASSERT SQLERRM='REQUEST_CONFLICT', SQLERRM; END;
  INSERT INTO pg_pass(name) VALUES ('G05 same request with another policy keeps REQUEST_CONFLICT');
  -- new request with the active policy works, and replays
  s := public.begin_my_routing_snapshot('99999999-0000-4000-8000-0000000000a3',v3,NULL);
  ASSERT (s->>'policy_id')::uuid = v3;
  ASSERT (public.begin_my_routing_snapshot('99999999-0000-4000-8000-0000000000a3',v3,NULL)->>'snapshot_id') = s->>'snapshot_id';
  INSERT INTO pg_pass(name) VALUES ('G06 new request with active v3 accepted and replays');
  -- a newer policy row supersedes v3 the same way (guard follows the newest row, not a fixed id)
  INSERT INTO routing_private.policies(request_id,body,digest)
  SELECT gen_random_uuid(), b, routing_private.hash(b) FROM (SELECT body||'{"policy_version":"local-test-v4"}' b FROM routing_private.policies WHERE policy_id=v3) x;
  BEGIN PERFORM public.begin_my_routing_snapshot(gen_random_uuid(),v3,NULL); RAISE EXCEPTION 'GUARD_TEST_V3_ACCEPTED_AFTER_V4';
  EXCEPTION WHEN OTHERS THEN ASSERT SQLERRM='ROUTING_POLICY_SUPERSEDED', SQLERRM; END;
  ASSERT (public.begin_my_routing_snapshot(gen_random_uuid(),(public.get_my_routing_overview()->>'policy_id')::uuid,NULL)->>'policy_id')
         = (public.get_my_routing_overview()->>'policy_id');
  INSERT INTO pg_pass(name) VALUES ('G07 guard follows the newest policy row (local v4 row, rolled back)');
END $t$;
SELECT 'PASS '||name FROM pg_pass ORDER BY n;
ROLLBACK;
