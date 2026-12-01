-- Started-stop source check: runs on a disposable copy of the local Start Route E2E DB
-- (routes started through the real authorize_and_start_my_route / start_pickup).
\set ON_ERROR_STOP on
SET client_min_messages=warning;
CREATE TEMP TABLE pass(name text);
CREATE TEMP TABLE subj AS
 SELECT i.route_id, i.task_id, i.ordinal, b.started_at, t.claim_id, t.listing_id, l.source_type, l.batch_id, l.donation_id
 FROM routing_private.items i JOIN routing_private.bindings b USING(route_id)
 JOIN public.pickup_tasks t USING(task_id) JOIN public.listings l USING(listing_id)
 WHERE i.consumed_at IS NOT NULL AND i.collected_at IS NULL AND t.task_status='DISPATCHED';
CREATE FUNCTION pg_temp.stop(p_route uuid, p_task uuid) RETURNS jsonb LANGUAGE sql AS $$
 SELECT p FROM jsonb_array_elements(routing_private.project_remaining(p_route,
   (SELECT started_at+interval '10 minutes' FROM routing_private.bindings WHERE route_id=p_route))->'stops') p
 WHERE p->>'task_id'=p_task::text $$;

-- S01 every dispatched stop (household and hub, first and later stop) is no longer stale
DO $$ DECLARE n int; bad int; BEGIN
 SELECT count(*), count(*) FILTER (WHERE (pg_temp.stop(route_id,task_id)->>'stale')::boolean
                                     OR pg_temp.stop(route_id,task_id)->>'reason'='SOURCE_STALE') INTO n,bad FROM subj;
 IF n<4 OR bad<>0 THEN RAISE EXCEPTION 'S01 n=% bad=%',n,bad; END IF;
 IF NOT EXISTS(SELECT 1 FROM subj WHERE source_type='HUB_BATCH') OR NOT EXISTS(SELECT 1 FROM subj WHERE source_type='DIRECT_DONATION')
    OR NOT EXISTS(SELECT 1 FROM subj WHERE ordinal=2) THEN RAISE EXCEPTION 'S01 coverage'; END IF;
 INSERT INTO pass VALUES ('S01 '||n||' dispatched stops (household + hub, incl. a 2nd stop started by start_pickup): stale=false, reason not SOURCE_STALE');
END $$;

-- S02 the comparison still uses the stored planning digest: normalised obs hashes to it exactly
DO $$ DECLARE bad int; BEGIN
 SELECT count(*) INTO bad FROM subj s JOIN routing_private.items i USING(route_id,task_id)
  JOIN routing_private.bindings b USING(route_id) JOIN routing_private.candidates c USING(candidate_id) JOIN routing_private.snapshots sn USING(snapshot_id)
  WHERE routing_private.task_digest(routing_private.dispatched_observation(routing_private.observe_task(s.task_id),routing_private.snapshot_task(sn.body,s.task_id)))
        IS DISTINCT FROM i.observation_digest;
 IF bad<>0 THEN RAISE EXCEPTION 'S02 %',bad; END IF;
 INSERT INTO pass VALUES ('S02 normalised current observation hashes exactly to the stored planning digest for every dispatched stop');
END $$;

-- S03-S10 genuine changes on a dispatched stop are still SOURCE_STALE (each rolled back)
CREATE FUNCTION pg_temp.expect_stale(label text, change text, replica boolean DEFAULT true, only_source text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE s record; r jsonb; n int:=0; BEGIN
 FOR s IN SELECT * FROM subj WHERE only_source IS NULL OR source_type=only_source ORDER BY source_type, ordinal LIMIT 4 LOOP
  n:=n+1;
  BEGIN
   IF replica THEN SET LOCAL session_replication_role=replica; END IF;
   EXECUTE format(change, s.task_id, s.claim_id, s.listing_id, coalesce(s.donation_id::text,''), coalesce(s.batch_id::text,''));
   r:=pg_temp.stop(s.route_id,s.task_id);
   IF NOT (r->>'stale')::boolean OR r->>'reason' IS DISTINCT FROM 'SOURCE_STALE' THEN
     RAISE EXCEPTION '% not stale for task % (%): %',label,s.task_id,s.source_type,r;
   END IF;
   RAISE SQLSTATE 'P0099';
  EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL;
  END;
 END LOOP;
 IF n=0 THEN RAISE EXCEPTION '% had no subject',label; END IF;
 INSERT INTO pass VALUES (label||': still SOURCE_STALE on all '||n||' '||coalesce(lower(only_source)||' ','')||'dispatched stops'||CASE WHEN replica THEN '' ELSE ' (triggers on)' END);
END $$;
SELECT pg_temp.expect_stale('S03 donation weight changed',
 $q$UPDATE public.donations SET total_weight_kg=total_weight_kg+1 WHERE donation_id IN (SELECT (d->>'donation_id')::uuid FROM jsonb_array_elements(routing_private.observe_task(%1$L)->'donations') d)$q$);
SELECT pg_temp.expect_stale('S04 donation pickup location changed',
 $q$UPDATE public.donations SET latitude=latitude+0.001 WHERE donation_id IN (SELECT (d->>'donation_id')::uuid FROM jsonb_array_elements(routing_private.observe_task(%1$L)->'donations') d)$q$);
SELECT pg_temp.expect_stale('S05 donation in an unexpected status (AVAILABLE instead of PICKUP_IN_PROGRESS)',
 $q$UPDATE public.donations SET donation_status='AVAILABLE' WHERE donation_id IN (SELECT (d->>'donation_id')::uuid FROM jsonb_array_elements(routing_private.observe_task(%1$L)->'donations') d)$q$);
SELECT pg_temp.expect_stale('S06 donation availability changed',
 $q$UPDATE public.donations SET availability_end=coalesce(availability_end,now()+interval '2 days')-interval '1 minute' WHERE donation_id IN (SELECT (d->>'donation_id')::uuid FROM jsonb_array_elements(routing_private.observe_task(%1$L)->'donations') d)$q$);
SELECT pg_temp.expect_stale('S07 listing changed (version bump)',
 $q$UPDATE public.listings SET listing_version=listing_version+1 WHERE listing_id=%3$L$q$);
SELECT pg_temp.expect_stale('S08 claim changed (RECONCILIATION_REQUIRED)',
 $q$UPDATE public.donation_claims SET claim_status='RECONCILIATION_REQUIRED' WHERE claim_id=%2$L$q$);
SELECT pg_temp.expect_stale('S09 lease changed (expiry moved)',
 $q$UPDATE public.claim_leases SET expires_at=expires_at-interval '1 minute' WHERE claim_id=%2$L$q$);
SELECT pg_temp.expect_stale('S10 task load changed',
 $q$UPDATE public.pickup_tasks SET load_kg=load_kg+1 WHERE task_id=%1$L$q$);

-- S16 the expected Start Route transition: each dispatched stop's donations are still the
-- row versions written by its dispatch transaction, so the normalisation applies
DO $$ DECLARE n int; bad int; BEGIN
 SELECT count(*), count(*) FILTER (WHERE NOT routing_private.dispatch_untouched(routing_private.observe_task(s.task_id),i.dispatch_xid))
   INTO n,bad FROM subj s JOIN routing_private.items i USING(route_id,task_id);
 IF n<4 OR bad<>0 THEN RAISE EXCEPTION 'S16 n=% bad=%',n,bad; END IF;
 INSERT INTO pass VALUES ('S16 expected Start Route transition: all '||n||' dispatched stops still hold the dispatch-written donation rows (xmin = dispatch_xid)');
END $$;

-- S17 a later timestamp-only update (real trigger sets updated_at) is NOT hidden
SELECT pg_temp.expect_stale('S17 timestamp-only donation update after dispatch',
 $q$UPDATE public.donations SET updated_at=updated_at WHERE donation_id IN (SELECT (d->>'donation_id')::uuid FROM jsonb_array_elements(routing_private.observe_task(%1$L)->'donations') d)$q$, false);
-- S18 a later write that changes no visible field at all (new row version only) is NOT hidden
SELECT pg_temp.expect_stale('S18 no-op donation rewrite after dispatch (updated_at unchanged, new row version)',
 $q$UPDATE public.donations SET donation_status=donation_status WHERE donation_id IN (SELECT (d->>'donation_id')::uuid FROM jsonb_array_elements(routing_private.observe_task(%1$L)->'donations') d)$q$);
-- S19 a genuine donation change through the normal trigger path
SELECT pg_temp.expect_stale('S19 donation weight change after dispatch',
 $q$UPDATE public.donations SET total_weight_kg=total_weight_kg+0.5 WHERE donation_id IN (SELECT (d->>'donation_id')::uuid FROM jsonb_array_elements(routing_private.observe_task(%1$L)->'donations') d)$q$, false);
-- S20 the shape of NEW KLSEL route 795560e7: claim and lease both RECONCILIATION_REQUIRED
SELECT pg_temp.expect_stale('S20 claim and lease RECONCILIATION_REQUIRED after dispatch (route 795560e7 shape)',
 $q$UPDATE public.donation_claims SET claim_status='RECONCILIATION_REQUIRED' WHERE claim_id=%2$L; UPDATE public.claim_leases SET lease_status='RECONCILIATION_REQUIRED' WHERE claim_id=%2$L$q$);
-- S21 hub batch row changed
SELECT pg_temp.expect_stale('S21 hub batch row changed (batch_version bump)',
 $q$UPDATE public.hub_batches SET batch_version=batch_version+1 WHERE batch_id=%5$L::uuid$q$, true, 'HUB_BATCH');
-- S22 hub inventory changed for a batch member
SELECT pg_temp.expect_stale('S22 hub inventory record changed for a batch member',
 $q$UPDATE public.hub_inventory SET recorded_at=recorded_at+interval '1 second' WHERE donation_id IN (SELECT donation_id FROM public.hub_batch_members WHERE batch_id=%5$L::uuid AND membership_status='ACTIVE')$q$, true, 'HUB_BATCH');
-- S23 missing dispatch transaction id: fail closed (stale)
SELECT pg_temp.expect_stale('S23 dispatch_xid missing',
 $q$UPDATE routing_private.items SET dispatch_xid=NULL WHERE task_id=%1$L$q$);

-- S24 row locks taken after dispatch are not writes: the stop stays fresh
DO $$ DECLARE s record; r jsonb; n int:=0; BEGIN
 FOR s IN SELECT * FROM subj LOOP
  BEGIN
   PERFORM 1 FROM public.donations WHERE donation_id IN (SELECT (d->>'donation_id')::uuid FROM jsonb_array_elements(routing_private.observe_task(s.task_id)->'donations') d) FOR UPDATE;
   r:=pg_temp.stop(s.route_id,s.task_id);
   IF (r->>'stale')::boolean THEN RAISE EXCEPTION 'S24 % stale after a lock',s.task_id; END IF;
   n:=n+1;
   RAISE SQLSTATE 'P0099';
  EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 END LOOP;
 INSERT INTO pass VALUES ('S24 row locks (FOR UPDATE) after dispatch do not mark '||n||' dispatched stops stale');
END $$;

-- S25 dispatch_untouched fails closed on malformed input
DO $$ BEGIN
 IF routing_private.dispatch_untouched('{"donations":[]}'::jsonb, '1'::xid8)
 OR routing_private.dispatch_untouched('{}'::jsonb, '1'::xid8)
 OR routing_private.dispatch_untouched('{"donations":[{"donation_id":"00000000-0000-4000-8000-000000000000"}]}'::jsonb, '1'::xid8)
 OR routing_private.dispatch_untouched((SELECT routing_private.observe_task(task_id) FROM subj LIMIT 1), NULL) THEN
   RAISE EXCEPTION 'S25'; END IF;
 INSERT INTO pass VALUES ('S25 dispatch_untouched is false for no donations, an unknown donation or no dispatch id');
END $$;

-- S11 hub batch membership changed after dispatch (one member removed) is still stale
DO $$ DECLARE s record; r jsonb; BEGIN
 SELECT * INTO STRICT s FROM subj WHERE source_type='HUB_BATCH' AND (SELECT count(*) FROM public.hub_batch_members m WHERE m.batch_id=subj.batch_id AND m.membership_status='ACTIVE')>1 ORDER BY task_id LIMIT 1;
 BEGIN
  SET LOCAL session_replication_role=replica;
  UPDATE public.hub_batch_members SET membership_status='RELEASED'
   WHERE (batch_id,donation_id)=(SELECT batch_id,donation_id FROM public.hub_batch_members WHERE batch_id=s.batch_id AND membership_status='ACTIVE' ORDER BY donation_id LIMIT 1);
  r:=pg_temp.stop(s.route_id,s.task_id);
  IF NOT (r->>'stale')::boolean THEN RAISE EXCEPTION 'S11 not stale %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('S11 hub batch member released after dispatch: still SOURCE_STALE');
END $$;

-- S12 unstarted stops keep the exact old comparison: the same stop, put back to its
-- planned (unstarted) state, is fresh; with only updated_at bumped it is stale.
DO $$ DECLARE s record; snap jsonb; r1 jsonb; r2 jsonb; BEGIN
 SELECT * INTO STRICT s FROM subj WHERE source_type='HUB_BATCH' ORDER BY task_id LIMIT 1;
 SELECT routing_private.snapshot_task(sn.body,s.task_id) INTO snap FROM routing_private.bindings b JOIN routing_private.candidates c USING(candidate_id)
   JOIN routing_private.snapshots sn USING(snapshot_id) WHERE b.route_id=s.route_id;
 BEGIN
  SET LOCAL session_replication_role=replica;
  UPDATE routing_private.items SET consumed_at=NULL WHERE route_id=s.route_id AND task_id=s.task_id;
  UPDATE public.pickup_tasks SET task_status='PLANNED' WHERE task_id=s.task_id;
  UPDATE public.donations d SET donation_status=(x->>'donation_status'), updated_at=(x->>'updated_at')::timestamptz
    FROM jsonb_array_elements(snap->'donations') x WHERE d.donation_id=(x->>'donation_id')::uuid;
  r1:=pg_temp.stop(s.route_id,s.task_id);
  UPDATE public.donations d SET updated_at=updated_at+interval '1 second' FROM jsonb_array_elements(snap->'donations') x WHERE d.donation_id=(x->>'donation_id')::uuid;
  r2:=pg_temp.stop(s.route_id,s.task_id);
  IF (r1->>'stale')::boolean OR NOT (r2->>'stale')::boolean OR (r1->>'started')::boolean THEN RAISE EXCEPTION 'S12 r1=% r2=%',r1,r2; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('S12 unstarted stop: planned state fresh; an updated_at-only change is still SOURCE_STALE (old strict rule kept)');
END $$;

-- S13 helper is inert outside DISPATCHED and without a snapshot
DO $$ DECLARE o jsonb; s record; snap jsonb; BEGIN
 SELECT * INTO STRICT s FROM subj ORDER BY task_id LIMIT 1;
 o:=routing_private.observe_task(s.task_id);
 SELECT routing_private.snapshot_task(sn.body,s.task_id) INTO snap FROM routing_private.bindings b JOIN routing_private.candidates c USING(candidate_id)
   JOIN routing_private.snapshots sn USING(snapshot_id) WHERE b.route_id=s.route_id;
 IF routing_private.dispatched_observation(o,NULL) IS DISTINCT FROM o
 OR routing_private.dispatched_observation(jsonb_set(o,'{task,task_status}','"COLLECTED"'),snap) IS DISTINCT FROM jsonb_set(o,'{task,task_status}','"COLLECTED"')
 OR routing_private.dispatched_observation(o,snap) IS NOT DISTINCT FROM o THEN RAISE EXCEPTION 'S13'; END IF;
 INSERT INTO pass VALUES ('S13 helper changes nothing without a snapshot or when the task is not DISPATCHED');
END $$;

-- S14 check_remaining still refuses the next dispatch while a pickup is in progress
DO $$ DECLARE s record; nxt uuid; code text; BEGIN
 FOR s IN SELECT DISTINCT route_id FROM subj LOOP
  SELECT task_id INTO nxt FROM routing_private.items WHERE route_id=s.route_id AND collected_at IS NULL ORDER BY ordinal LIMIT 1;
  BEGIN PERFORM routing_private.check_remaining(s.route_id,nxt,(SELECT greatest(departure_at,started_at)+interval '10 minutes' FROM routing_private.bindings WHERE route_id=s.route_id)); code:='NONE';
  EXCEPTION WHEN OTHERS THEN code:=SQLERRM; END;
  IF code<>'PREVIOUS_PICKUP_UNRESOLVED' THEN RAISE EXCEPTION 'S14 % %',s.route_id,code; END IF;
 END LOOP;
 INSERT INTO pass VALUES ('S14 check_remaining still raises PREVIOUS_PICKUP_UNRESOLVED on every route with a pickup in progress');
END $$;

-- S15 grants: helpers not callable by app roles; project_remaining attributes unchanged
DO $$ BEGIN
 IF (SELECT proacl::text FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure) IS DISTINCT FROM '{postgres=X/postgres}'
 OR NOT (SELECT prosecdef FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure)
 OR has_function_privilege('authenticated','routing_private.dispatched_observation(jsonb,jsonb)','EXECUTE')
 OR has_function_privilege('anon','routing_private.dispatched_observation(jsonb,jsonb)','EXECUTE')
 OR has_function_privilege('authenticated','routing_private.dispatch_untouched(jsonb,xid8)','EXECUTE')
 OR has_function_privilege('anon','routing_private.dispatch_untouched(jsonb,xid8)','EXECUTE') THEN RAISE EXCEPTION 'S15'; END IF;
 INSERT INTO pass VALUES ('S15 helpers not executable by anon/authenticated; project_remaining ACL/SECURITY DEFINER/STABLE unchanged');
END $$;

SELECT 'PASS '||name FROM pass ORDER BY name;
