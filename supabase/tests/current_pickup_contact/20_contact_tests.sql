-- get_my_current_pickup_contact: authority, privacy and data tests.
-- Runs on a disposable copy of the local Start Route E2E DB with today's migrations
-- applied, clock pinned inside the leases (see run_contact_tests.sh). Every fixture
-- change is made in a subtransaction that is rolled back.
\set ON_ERROR_STOP on
SET client_min_messages=warning;
CREATE TEMP TABLE pass(name text);

-- Call the RPC as the authenticated role with p_ngo signed in. Returns the row as jsonb,
-- or {"error": <message>}. The role switch is undone with the subtransaction.
CREATE FUNCTION pg_temp.call(p_ngo uuid, p_route uuid, p_task uuid) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE res jsonb; n int; BEGIN
 BEGIN
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_ngo::text,''), true);
  SET LOCAL ROLE authenticated;
  SELECT jsonb_agg(to_jsonb(x)), count(*) INTO res, n FROM public.get_my_current_pickup_contact(p_route,p_task) x;
  IF n<>1 THEN res:=jsonb_build_object('error','ROWS_'||n); ELSE res:=res->0; END IF;
  RAISE SQLSTATE 'P0098';
 EXCEPTION WHEN SQLSTATE 'P0098' THEN NULL;
  WHEN OTHERS THEN res:=jsonb_build_object('error',SQLERRM);
 END;
 PERFORM set_config('request.jwt.claim.sub','',true);
 RETURN res;
END $$;
CREATE FUNCTION pg_temp.denied(j jsonb) RETURNS boolean LANGUAGE sql AS $$ SELECT j->>'error'='PICKUP_CONTACT_UNAVAILABLE' $$;

-- Subjects: the current stop of each started route.
CREATE TEMP TABLE cur AS
 SELECT b.route_id, b.ngo_id, i.task_id, i.ordinal, t.claim_id, l.listing_id, l.source_type, l.donation_id, l.batch_id
   FROM routing_private.bindings b JOIN routing_private.items i USING(route_id)
   JOIN public.pickup_tasks t USING(task_id) JOIN public.listings l USING(listing_id)
  WHERE b.closed_at IS NULL AND i.consumed_at IS NOT NULL AND i.collected_at IS NULL AND t.task_status='DISPATCHED';
CREATE TEMP VIEW direct AS SELECT * FROM cur WHERE source_type='DIRECT_DONATION' ORDER BY route_id LIMIT 1;
CREATE TEMP VIEW hub AS SELECT * FROM cur WHERE source_type='HUB_BATCH' ORDER BY route_id LIMIT 1;

-- Generic: run a fixture change, then expect a denial for the subject.
CREATE FUNCTION pg_temp.expect_denied(label text, p_route uuid, p_task uuid, p_ngo uuid, change text, replica boolean DEFAULT true) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb; BEGIN
 BEGIN
  IF replica THEN SET LOCAL session_replication_role=replica; END IF;
  IF change IS NOT NULL THEN EXECUTE change; END IF;
  SET LOCAL session_replication_role=origin;
  r:=pg_temp.call(p_ngo,p_route,p_task);
  IF NOT pg_temp.denied(r) THEN RAISE EXCEPTION '% not denied: %',label,r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES (label||': PICKUP_CONTACT_UNAVAILABLE');
END $$;

-- T01 authorized current direct pickup: the donor's name and normalised phone
DO $$ DECLARE s record; r jsonb; donor uuid; BEGIN
 SELECT * INTO STRICT s FROM direct;
 SELECT donor_user_id INTO donor FROM public.donations WHERE donation_id=s.donation_id;
 BEGIN
  UPDATE public.user_profiles SET full_name='Aisyah Rahman', phone_number='012-345 6789' WHERE user_id=donor;
  r:=pg_temp.call(s.ngo_id,s.route_id,s.task_id);
  IF r->>'task_id'<>s.task_id::text OR r->>'source_type'<>'DIRECT_DONATION' OR r->>'contact_name'<>'Aisyah Rahman' OR r->>'contact_phone'<>'0123456789'
     OR (SELECT count(*) FROM jsonb_object_keys(r))<>4 THEN RAISE EXCEPTION 'T01 %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('T01 current direct pickup: donor full_name and normalised phone (exactly 4 fields)');
END $$;

-- T02 authorized current hub pickup: hub name and the hub's registered phone (its admin's
-- profile), never a constituent donor's phone or name (T09)
DO $$ DECLARE s record; r jsonb; admin uuid; hname text; k int:=0; BEGIN
 FOR s IN SELECT * FROM cur WHERE source_type='HUB_BATCH' LOOP
  SELECT h.admin_user_id, h.hub_name INTO admin, hname FROM public.hub_batches hb JOIN public.community_hubs h USING(hub_id) WHERE hb.batch_id=s.batch_id;
  BEGIN
   -- The local fixture created hub donations from the hub admin's account; give the
   -- batch members a separate donor with distinctive details so the check is real.
   SET LOCAL session_replication_role=replica;
   UPDATE public.donations SET donor_user_id=(SELECT user_id FROM public.user_profiles WHERE role='DONOR' AND user_id<>admin ORDER BY user_id LIMIT 1)
    WHERE donation_id IN (SELECT donation_id FROM public.hub_batch_members WHERE batch_id=s.batch_id AND membership_status='ACTIVE');
   SET LOCAL session_replication_role=origin;
   UPDATE public.user_profiles SET phone_number='+60 3-1234 5678' WHERE user_id=admin;
   UPDATE public.user_profiles SET phone_number='0199999999', full_name='Constituent Donor'
    WHERE user_id IN (SELECT d.donor_user_id FROM public.hub_batch_members m JOIN public.donations d USING(donation_id) WHERE m.batch_id=s.batch_id AND m.membership_status='ACTIVE');
   IF NOT EXISTS (SELECT 1 FROM public.hub_batch_members m JOIN public.donations d USING(donation_id) JOIN public.user_profiles u ON u.user_id=d.donor_user_id
                   WHERE m.batch_id=s.batch_id AND u.phone_number='0199999999' AND d.donor_user_id<>admin) THEN RAISE EXCEPTION 'T09 setup'; END IF;
   r:=pg_temp.call(s.ngo_id,s.route_id,s.task_id);
   IF r->>'source_type'<>'HUB_BATCH' OR r->>'contact_name' IS DISTINCT FROM hname OR r->>'contact_phone'<>'+60312345678' THEN RAISE EXCEPTION 'T02 %',r; END IF;
   IF r::text LIKE '%0199999999%' OR r::text LIKE '%Constituent Donor%' THEN RAISE EXCEPTION 'T09 donor leaked %',r; END IF;
   k:=k+1;
   RAISE SQLSTATE 'P0099';
  EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 END LOOP;
 IF k<2 THEN RAISE EXCEPTION 'T02 coverage %',k; END IF;
 INSERT INTO pass VALUES ('T02 current hub pickup ('||k||' routes): hub_name and the hub admin''s registered phone');
 INSERT INTO pass VALUES ('T09 hub batch: constituent donors'' names and phones never returned (set to distinctive values, absent from the result)');
END $$;

-- T03 cross-NGO: another NGO's route/task, and own route with another NGO's task
DO $$ DECLARE a record; b record; BEGIN
 SELECT * INTO STRICT a FROM direct; SELECT * INTO STRICT b FROM hub;
 IF NOT pg_temp.denied(pg_temp.call(b.ngo_id,a.route_id,a.task_id)) OR NOT pg_temp.denied(pg_temp.call(a.ngo_id,b.route_id,b.task_id))
 OR NOT pg_temp.denied(pg_temp.call(a.ngo_id,a.route_id,b.task_id)) OR NOT pg_temp.denied(pg_temp.call(b.ngo_id,b.route_id,a.task_id)) THEN RAISE EXCEPTION 'T03'; END IF;
 INSERT INTO pass VALUES ('T03 cross-NGO: another NGO''s route/task, or own route with a foreign task: same PICKUP_CONTACT_UNAVAILABLE as a missing stop');
END $$;

-- T04 upcoming stops: not yet dispatched, and dispatched-but-not-current (an earlier stop unresolved)
SELECT pg_temp.expect_denied('T04a upcoming (planned, not started) stop', route_id, task_id, ngo_id,
 format($q$UPDATE routing_private.items SET consumed_at=NULL WHERE task_id=%L; UPDATE public.pickup_tasks SET task_status='PLANNED' WHERE task_id=%L$q$, task_id, task_id)) FROM hub;
SELECT pg_temp.expect_denied('T04b later stop while an earlier stop is unresolved', i2.route_id, i2.task_id, b.ngo_id,
 format($q$UPDATE routing_private.items SET collected_at=NULL WHERE route_id=%L AND ordinal=1$q$, i2.route_id))
 FROM routing_private.items i2 JOIN routing_private.bindings b USING(route_id)
 WHERE i2.ordinal=2 AND i2.consumed_at IS NOT NULL AND i2.collected_at IS NULL AND EXISTS(SELECT 1 FROM routing_private.items i1 WHERE i1.route_id=i2.route_id AND i1.ordinal=1 AND i1.collected_at IS NOT NULL);

-- T05 completed stop
DO $$ DECLARE s record; BEGIN
 SELECT b.route_id, b.ngo_id, i.task_id INTO STRICT s FROM routing_private.items i JOIN routing_private.bindings b USING(route_id) WHERE i.collected_at IS NOT NULL LIMIT 1;
 IF NOT pg_temp.denied(pg_temp.call(s.ngo_id,s.route_id,s.task_id)) THEN RAISE EXCEPTION 'T05'; END IF;
 INSERT INTO pass VALUES ('T05 completed (collected) stop: PICKUP_CONTACT_UNAVAILABLE');
END $$;

-- T06 expired / released
SELECT pg_temp.expect_denied('T06a lease expiry passed (lease row still ACTIVE, recovery not yet run)', route_id, task_id, ngo_id,
 format($q$UPDATE public.claim_leases SET issued_at=clock_timestamp()-interval '7 hours', expires_at=clock_timestamp()-interval '1 minute' WHERE claim_id=%L$q$, claim_id)) FROM direct;
SELECT pg_temp.expect_denied('T06b claim and lease EXPIRED', route_id, task_id, ngo_id,
 format($q$UPDATE public.donation_claims SET claim_status='EXPIRED' WHERE claim_id=%L; UPDATE public.claim_leases SET lease_status='EXPIRED' WHERE claim_id=%L$q$, claim_id, claim_id)) FROM hub;
SELECT pg_temp.expect_denied('T06c claim and lease RELEASED', route_id, task_id, ngo_id,
 format($q$UPDATE public.donation_claims SET claim_status='RELEASED' WHERE claim_id=%L; UPDATE public.claim_leases SET lease_status='RELEASED' WHERE claim_id=%L$q$, claim_id, claim_id)) FROM direct;
SELECT pg_temp.expect_denied('T06d stop released from the route', route_id, task_id, ngo_id,
 format($q$UPDATE routing_private.items SET released_at=clock_timestamp() WHERE task_id=%L$q$, task_id)) FROM hub;
SELECT pg_temp.expect_denied('T06e listing expired', route_id, task_id, ngo_id,
 format($q$UPDATE public.listings SET listing_expires_at=clock_timestamp()-interval '1 minute' WHERE listing_id=%L$q$, listing_id)) FROM direct;

-- T07 reconciliation / custody restrictions
SELECT pg_temp.expect_denied('T07a claim and lease RECONCILIATION_REQUIRED', route_id, task_id, ngo_id,
 format($q$UPDATE public.donation_claims SET claim_status='RECONCILIATION_REQUIRED' WHERE claim_id=%L; UPDATE public.claim_leases SET lease_status='RECONCILIATION_REQUIRED' WHERE claim_id=%L$q$, claim_id, claim_id)) FROM direct;
SELECT pg_temp.expect_denied('T07b open claim reconciliation case (claim still ACTIVE)', route_id, task_id, ngo_id,
 format($q$INSERT INTO public.claim_reconciliation_cases(case_id,claim_id,listing_id,donation_id,source_type,case_status,opened_at)
   SELECT gen_random_uuid(),%L,%L,(SELECT donation_id FROM public.listings WHERE listing_id=%L),%L,'OPEN',clock_timestamp()$q$, claim_id, listing_id, listing_id, source_type)) FROM direct;
SELECT pg_temp.expect_denied('T07c open whole-route interruption case', route_id, task_id, ngo_id,
 format($q$INSERT INTO resolution_private.cases(case_id,route_id,ngo_id,version,status,reason,manifest_digest,created_at)
   VALUES (gen_random_uuid(),%L,%L,1,'AWAITING_EVIDENCE','TEST','x',clock_timestamp())$q$, route_id, ngo_id)) FROM hub;
SELECT pg_temp.expect_denied('T07d stop deferred for reconciliation', route_id, task_id, ngo_id,
 format($q$INSERT INTO routing_private.deferred_stops(route_id,task_id,claim_id,ngo_id,request_id,status,reason,deferred_at)
   VALUES (%L,%L,%L,%L,gen_random_uuid(),'DEFERRED','RECONCILIATION_REQUIRED',clock_timestamp())$q$, route_id, task_id, claim_id, ngo_id)) FROM direct;
SELECT pg_temp.expect_denied('T07e stop detached from the route', route_id, task_id, ngo_id,
 format($q$INSERT INTO routing_private.detached_stops(route_id,task_id,claim_id,ngo_id,request_id,reason,projection,original_stop,detached_at)
   VALUES (%L,%L,%L,%L,gen_random_uuid(),'SOURCE_STALE','{}','{}',clock_timestamp())$q$, route_id, task_id, claim_id, ngo_id)) FROM hub;

-- T08 missing or invalid name / phone: nulls, never invented
DO $$ DECLARE s record; r jsonb; donor uuid; ph text; BEGIN
 SELECT * INTO STRICT s FROM direct;
 SELECT donor_user_id INTO donor FROM public.donations WHERE donation_id=s.donation_id;
 FOREACH ph IN ARRAY ARRAY[NULL,'','call me','12345','+6012345678901234567'] LOOP
  BEGIN
   UPDATE public.user_profiles SET full_name='  ', phone_number=ph WHERE user_id=donor;
   r:=pg_temp.call(s.ngo_id,s.route_id,s.task_id);
   IF r ? 'error' OR r->'contact_name'<>'null'::jsonb OR r->'contact_phone'<>'null'::jsonb OR r->>'task_id'<>s.task_id::text THEN RAISE EXCEPTION 'T08 % -> %',ph,r; END IF;
   RAISE SQLSTATE 'P0099';
  EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 END LOOP;
 INSERT INTO pass VALUES ('T08 blank name and missing/invalid phones (null, empty, text, too short, too long): row returned with null name/phone');
END $$;

-- T10 invalid route/task combinations and route-level authority
DO $$ DECLARE s record; BEGIN
 SELECT * INTO STRICT s FROM direct;
 IF NOT pg_temp.denied(pg_temp.call(s.ngo_id,gen_random_uuid(),s.task_id))
 OR NOT pg_temp.denied(pg_temp.call(s.ngo_id,s.route_id,gen_random_uuid()))
 OR NOT pg_temp.denied(pg_temp.call(s.ngo_id,NULL,s.task_id))
 OR NOT pg_temp.denied(pg_temp.call(s.ngo_id,s.route_id,NULL))
 OR NOT pg_temp.denied(pg_temp.call(s.ngo_id,s.task_id,s.route_id)) THEN RAISE EXCEPTION 'T10a'; END IF;
 INSERT INTO pass VALUES ('T10a unknown route, unknown task, NULLs and swapped ids: PICKUP_CONTACT_UNAVAILABLE');
END $$;
SELECT pg_temp.expect_denied('T10b route not IN_PROGRESS (AUTHORISED)', route_id, task_id, ngo_id,
 format($q$UPDATE public.pickup_routes SET route_status='AUTHORISED' WHERE route_id=%L$q$, route_id)) FROM direct;
SELECT pg_temp.expect_denied('T10c route binding closed', route_id, task_id, ngo_id,
 format($q$UPDATE routing_private.bindings SET closed_at=clock_timestamp() WHERE route_id=%L$q$, route_id)) FROM hub;
SELECT pg_temp.expect_denied('T10d route validation reference drifted', route_id, task_id, ngo_id,
 format($q$UPDATE public.pickup_routes SET validation_reference='other' WHERE route_id=%L$q$, route_id)) FROM direct;
SELECT pg_temp.expect_denied('T10e task status no longer DISPATCHED', route_id, task_id, ngo_id,
 format($q$UPDATE public.pickup_tasks SET task_status='COLLECTED' WHERE task_id=%L$q$, task_id)) FROM hub;

-- T11 privileges and role restrictions
DO $$ DECLARE s record; r jsonb; donor uuid; BEGIN
 SELECT * INTO STRICT s FROM direct;
 IF has_function_privilege('anon','public.get_my_current_pickup_contact(uuid,uuid)','EXECUTE')
 OR has_function_privilege('service_role','public.get_my_current_pickup_contact(uuid,uuid)','EXECUTE')
 OR NOT has_function_privilege('authenticated','public.get_my_current_pickup_contact(uuid,uuid)','EXECUTE')
 OR (SELECT proacl::text FROM pg_proc WHERE oid='public.get_my_current_pickup_contact(uuid,uuid)'::regprocedure) IS DISTINCT FROM '{postgres=X/postgres,authenticated=X/postgres}'
 OR NOT (SELECT prosecdef AND provolatile='s' AND proconfig::text='{"search_path=pg_catalog, pg_temp"}' FROM pg_proc WHERE oid='public.get_my_current_pickup_contact(uuid,uuid)'::regprocedure)
 THEN RAISE EXCEPTION 'T11a'; END IF;
 IF pg_temp.call(NULL,s.route_id,s.task_id)->>'error'<>'UNAUTHENTICATED' THEN RAISE EXCEPTION 'T11b'; END IF;
 SELECT donor_user_id INTO donor FROM public.donations WHERE donation_id=s.donation_id;
 IF pg_temp.call(donor,s.route_id,s.task_id)->>'error'<>'ACTIVE_NGO_ONLY' THEN RAISE EXCEPTION 'T11c'; END IF;
 BEGIN
  UPDATE public.ngo_profiles SET active_flag=false WHERE user_id=s.ngo_id;
  IF pg_temp.call(s.ngo_id,s.route_id,s.task_id)->>'error'<>'ACTIVE_NGO_ONLY' THEN RAISE EXCEPTION 'T11d'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('T11 EXECUTE: authenticated only (not PUBLIC, anon or service_role); SECURITY DEFINER, STABLE, search_path pg_catalog,pg_temp; no sign-in -> UNAUTHENTICATED; donor or inactive NGO -> ACTIVE_NGO_ONLY');
END $$;
DO $$ DECLARE s record; ok boolean:=false; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  SET LOCAL ROLE anon;
  PERFORM * FROM public.get_my_current_pickup_contact(s.route_id,s.task_id);
 EXCEPTION WHEN insufficient_privilege THEN ok:=true; END;
 IF NOT ok THEN RAISE EXCEPTION 'T11e'; END IF;
 INSERT INTO pass VALUES ('T11e anon role: permission denied');
END $$;

-- T12 no writes: every relevant table is byte-identical after authorised and denied calls
DO $$ DECLARE before text; after text; s record; BEGIN
 SELECT md5(string_agg(x,'|' ORDER BY x)) INTO before FROM (
   SELECT c::text x FROM public.donation_claims c UNION ALL SELECT le::text FROM public.claim_leases le
   UNION ALL SELECT r::text FROM public.pickup_routes r UNION ALL SELECT t::text FROM public.pickup_tasks t
   UNION ALL SELECT d::text FROM public.donations d UNION ALL SELECT l::text FROM public.listings l
   UNION ALL SELECT i::text FROM routing_private.items i UNION ALL SELECT b::text FROM routing_private.bindings b
   UNION ALL SELECT u::text FROM public.user_profiles u UNION ALL SELECT h::text FROM public.community_hubs h
   UNION ALL SELECT a::text FROM public.audit_events a) z;
 FOR s IN SELECT * FROM cur LOOP
  PERFORM pg_temp.call(s.ngo_id,s.route_id,s.task_id);
  PERFORM pg_temp.call(s.ngo_id,s.route_id,gen_random_uuid());
 END LOOP;
 SELECT md5(string_agg(x,'|' ORDER BY x)) INTO after FROM (
   SELECT c::text x FROM public.donation_claims c UNION ALL SELECT le::text FROM public.claim_leases le
   UNION ALL SELECT r::text FROM public.pickup_routes r UNION ALL SELECT t::text FROM public.pickup_tasks t
   UNION ALL SELECT d::text FROM public.donations d UNION ALL SELECT l::text FROM public.listings l
   UNION ALL SELECT i::text FROM routing_private.items i UNION ALL SELECT b::text FROM routing_private.bindings b
   UNION ALL SELECT u::text FROM public.user_profiles u UNION ALL SELECT h::text FROM public.community_hubs h
   UNION ALL SELECT a::text FROM public.audit_events a) z;
 IF before IS DISTINCT FROM after THEN RAISE EXCEPTION 'T12'; END IF;
 INSERT INTO pass VALUES ('T12 claims, leases, routes, tasks, donations, listings, route items/bindings, profiles, hubs and audit log unchanged by allowed and denied calls');
END $$;

SELECT 'PASS '||name FROM pass ORDER BY name;
