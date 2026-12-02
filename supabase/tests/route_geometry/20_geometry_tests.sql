-- Route geometry: storage, verification, privacy, authorization, drift and compatibility.
-- Disposable copy of the local Start Route E2E DB + star fixture (see run_geometry_tests.sh).
-- Fixture changes are made inside subtransactions that are rolled back.
\set ON_ERROR_STOP on
SET client_min_messages=warning;
CREATE TEMP TABLE pass(name text);
GRANT ALL ON pass TO PUBLIC;

-- Call as the graph worker. Returns the result or {"error": message}.
CREATE FUNCTION pg_temp.store(p_matrix uuid, p_paths jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE res jsonb; BEGIN
 BEGIN
  SET LOCAL ROLE geolock_graph_worker;
  res:=to_jsonb(public.store_routing_matrix_paths(p_matrix,p_paths));
  RESET ROLE;
 EXCEPTION WHEN OTHERS THEN res:=jsonb_build_object('error',SQLERRM); END;
 RESET ROLE; RETURN res;
END $$;
-- Call a geometry read as the authenticated role with p_ngo signed in.
CREATE FUNCTION pg_temp.geo(p_ngo uuid, p_fn text, p_id uuid, p_role text DEFAULT 'authenticated') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE res jsonb; BEGIN
 BEGIN
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_ngo::text,''), true);
  EXECUTE format('SET LOCAL ROLE %I', p_role);
  EXECUTE format('SELECT public.%I($1)', p_fn) INTO res USING p_id;
  RAISE SQLSTATE 'P0098';
 EXCEPTION WHEN SQLSTATE 'P0098' THEN NULL;
  WHEN OTHERS THEN res:=jsonb_build_object('error',SQLERRM);
 END;
 PERFORM set_config('request.jwt.claim.sub','',true);
 RETURN res;
END $$;
CREATE FUNCTION pg_temp.statuses(j jsonb) RETURNS text LANGUAGE sql AS $$
 SELECT string_agg(l->>'kind'||':'||(l->>'status'), ',' ORDER BY (l->>'seq')::int) FROM jsonb_array_elements(j->'legs') l $$;
-- Any coordinates anywhere in the legs?
CREATE FUNCTION pg_temp.points(j jsonb) RETURNS int LANGUAGE sql AS $$
 SELECT coalesce(sum(jsonb_array_length(coalesce(l->'points','[]'))),0)::int FROM jsonb_array_elements(coalesce(j->'legs','[]')) l $$;
-- Make a stop's claim, lease and listing visible again (they are COMPLETED in the fixture).
CREATE FUNCTION pg_temp.reopen(p_task uuid) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
 SET LOCAL session_replication_role=replica;
 UPDATE public.donation_claims SET claim_status='ACTIVE' WHERE claim_id=(SELECT claim_id FROM public.pickup_tasks WHERE task_id=p_task);
 UPDATE public.claim_leases SET lease_status='ACTIVE', expires_at=clock_timestamp()+interval '6 hours' WHERE claim_id=(SELECT claim_id FROM public.pickup_tasks WHERE task_id=p_task);
 UPDATE public.listings SET listing_status='CLAIMED' WHERE listing_id=(SELECT listing_id FROM public.pickup_tasks WHERE task_id=p_task);
 SET LOCAL session_replication_role=origin;
END $$;

CREATE TEMP TABLE m0 AS SELECT matrix_id, md5(body::text) b, digest FROM routing_private.matrices;
-- Two-stop route of NGO d4bb (stop 1 collected, stop 2 in progress); matrix 1001/1011/1012.
CREATE TEMP TABLE R AS SELECT b.route_id, b.ngo_id, b.candidate_id, s.matrix_id,
  (SELECT task_id FROM routing_private.items WHERE route_id=b.route_id AND ordinal=1) t1,
  (SELECT task_id FROM routing_private.items WHERE route_id=b.route_id AND ordinal=2) t2
  FROM routing_private.bindings b JOIN routing_private.candidates c USING(candidate_id) JOIN routing_private.snapshots s USING(snapshot_id)
 WHERE b.route_id='2261d446-3cf9-4ca9-bbb6-32bc23777f9f';
-- One-stop route of NGO 1280 (stop dispatched, claim ACTIVE).
CREATE TEMP TABLE R1 AS SELECT b.route_id, b.ngo_id, b.candidate_id, s.matrix_id,
  (SELECT task_id FROM routing_private.items WHERE route_id=b.route_id) t1
  FROM routing_private.bindings b JOIN routing_private.candidates c USING(candidate_id) JOIN routing_private.snapshots s USING(snapshot_id)
 WHERE b.route_id='25e5d4bb-1d83-47fe-9908-68d5ca34fe22';

------------------------------------------------------------------ storage
-- S01 every one of the 6 local matrices accepts its star paths (n(n-1) arcs each),
-- except matrix bfab (kept without paths as an "old route" for C01).
DO $$ DECLARE x record; r jsonb; k int:=0; BEGIN
 FOR x IN SELECT matrix_id, jsonb_array_length(body->'node_order') n FROM routing_private.matrices WHERE matrix_id<>'bfab5c3e-b112-4ea9-b14f-7239f48dd9da' LOOP
  r:=pg_temp.store(x.matrix_id, public.test_star_paths(x.matrix_id));
  IF r IS DISTINCT FROM to_jsonb(x.n*(x.n-1)) THEN RAISE EXCEPTION 'S01 % %',x.matrix_id,r; END IF;
  k:=k+1;
 END LOOP;
 IF k<>5 OR (SELECT count(*) FROM routing_private.matrix_arc_paths)<>6+2+2+2+2 THEN RAISE EXCEPTION 'S01 count'; END IF;
 INSERT INTO pass VALUES ('S01 worker stores verified paths for 5 matrices (14 arcs, every off-diagonal pair)');
END $$;

-- S02 stored distance/duration equal the matrix cell; matrices are byte-identical afterwards
DO $$ BEGIN
 IF EXISTS (SELECT 1 FROM routing_private.matrix_arc_paths p JOIN routing_private.matrices m USING(matrix_id)
   WHERE p.distance_km <> (routing_private.arc(m.body,p.from_node,p.to_node)->>'km')::numeric
      OR p.travel_minutes <> (routing_private.arc(m.body,p.from_node,p.to_node)->>'minutes')::numeric
      OR p.network_snapshot_id <> (SELECT coverage_snapshot FROM routing_private.graphs g WHERE g.graph_id=m.graph_id)) THEN RAISE EXCEPTION 'S02 cells'; END IF;
 IF EXISTS (SELECT 1 FROM m0 JOIN routing_private.matrices m USING(matrix_id) WHERE md5(m.body::text)<>m0.b OR m.digest<>m0.digest)
 OR (SELECT count(*) FROM routing_private.matrices)<>(SELECT count(*) FROM m0) THEN RAISE EXCEPTION 'S02 matrix changed'; END IF;
 INSERT INTO pass VALUES ('S02 each stored arc equals its matrix cell exactly; matrix bodies and digests unchanged');
END $$;

-- S03 idempotent retry returns the count; a different path set for the same matrix conflicts
DO $$ DECLARE m uuid:=(SELECT matrix_id FROM R); p jsonb; r jsonb; BEGIN
 r:=pg_temp.store(m, public.test_star_paths(m));
 IF r<>'6' THEN RAISE EXCEPTION 'S03 retry %',r; END IF;
 -- same costs, different but valid-looking arc order in the payload: still identical set
 p:=(SELECT jsonb_agg(x ORDER BY x->>1 DESC, x->>0 DESC) FROM jsonb_array_elements(public.test_star_paths(m)) x);
 r:=pg_temp.store(m, p);
 IF r<>'6' THEN RAISE EXCEPTION 'S03 reordered %',r; END IF;
 p:=jsonb_set(public.test_star_paths(m), '{0,2}', jsonb_build_array(
    (SELECT edge_id FROM public.road_network_edges WHERE source_node=1001 AND target_node=1000),
    (SELECT edge_id FROM public.road_network_edges WHERE source_node=1000 AND target_node=999),
    (SELECT edge_id FROM public.road_network_edges WHERE source_node=999 AND target_node=1000),
    (SELECT edge_id FROM public.road_network_edges WHERE source_node=1000 AND target_node=1011)));
 r:=pg_temp.store(m, p);
 IF r->>'error' IS DISTINCT FROM 'REQUEST_CONFLICT' THEN RAISE EXCEPTION 'S03 conflict %',r; END IF;
 INSERT INTO pass VALUES ('S03 idempotent: identical set (any order) returns 6; a different set is REQUEST_CONFLICT');
END $$;

-- S04 rejections, each all-or-nothing (on the unstored matrix bfab: nothing may appear)
DO $$ DECLARE m uuid:='bfab5c3e-b112-4ea9-b14f-7239f48dd9da'; good jsonb; e1 int; e2 int; r jsonb; c record; BEGIN
 good:=public.test_star_paths(m);
 e1:=(SELECT edge_id FROM public.road_network_edges WHERE source_node=1001 AND target_node=1000);
 e2:=(SELECT edge_id FROM public.road_network_edges WHERE source_node=1000 AND target_node=1018);
 FOR c IN SELECT * FROM (VALUES
   ('missing arc', good-1, 'ROUTE_PATH_COVERAGE'),
   ('extra arc', good||jsonb_build_array(jsonb_build_array('1001','1018',jsonb_build_array(e1,e2))), 'ROUTE_PATH_COVERAGE'),
   ('duplicate arc', jsonb_build_array(good->0, good->0), 'ROUTE_PATH_COVERAGE'),
   ('node not in matrix', jsonb_set(good,'{0,0}','"1002"'), 'ROUTE_PATH_COVERAGE'),
   ('self arc', jsonb_build_array(jsonb_build_array('1001','1001',jsonb_build_array(e1)), good->1), 'ROUTE_PATH_COVERAGE'),
   ('wrong end node', jsonb_set(good,'{0,2}',jsonb_build_array(e1,(SELECT edge_id FROM public.road_network_edges WHERE source_node=1000 AND target_node=1017))), 'ROUTE_PATH_REJECTED'),
   ('wrong start node', jsonb_set(good,'{0,2}',jsonb_build_array((SELECT edge_id FROM public.road_network_edges WHERE source_node=1017 AND target_node=1000),e2)), 'ROUTE_PATH_REJECTED'),
   ('discontinuous', jsonb_set(good,'{0,2}',jsonb_build_array(e1,(SELECT edge_id FROM public.road_network_edges WHERE source_node=999 AND target_node=1000),e2)), 'ROUTE_PATH_REJECTED'),
   ('reversed edges', jsonb_set(good,'{0,2}',jsonb_build_array(e2,e1)), 'ROUTE_PATH_REJECTED'),
   ('unknown edge', jsonb_set(good,'{0,2}',jsonb_build_array(e1,2000000000)), 'ROUTE_PATH_REJECTED'),
   ('cost differs from matrix (detour)', jsonb_set(good,'{0,2}',jsonb_build_array(e1,
        (SELECT edge_id FROM public.road_network_edges WHERE source_node=1000 AND target_node=999),
        (SELECT edge_id FROM public.road_network_edges WHERE source_node=999 AND target_node=1000),e2)), 'ROUTE_PATH_REJECTED'),
   ('string edge id', jsonb_set(good,'{0,2}',jsonb_build_array(e1::text,e2)), 'INVALID_ROUTE_PATHS'),
   ('fractional edge id', jsonb_set(good,'{0,2}',jsonb_build_array(e1+0.5,e2)), 'INVALID_ROUTE_PATHS'),
   ('negative edge id', jsonb_set(good,'{0,2}',jsonb_build_array(-e1,e2)), 'INVALID_ROUTE_PATHS'),
   ('empty path', jsonb_set(good,'{0,2}','[]'), 'INVALID_ROUTE_PATHS'),
   ('not an array', '{"a":1}'::jsonb, 'INVALID_ROUTE_PATHS'),
   ('node as number', jsonb_set(good,'{0,0}','1001'), 'INVALID_ROUTE_PATHS')) v(label, paths, err) LOOP
  r:=pg_temp.store(m, c.paths);
  IF r->>'error' IS DISTINCT FROM c.err THEN RAISE EXCEPTION 'S04 % -> %',c.label,r; END IF;
  IF EXISTS (SELECT 1 FROM routing_private.matrix_arc_paths WHERE matrix_id=m) THEN RAISE EXCEPTION 'S04 % partial',c.label; END IF;
 END LOOP;
 r:=pg_temp.store('00000000-0000-4000-8000-00000000dead', good);
 IF r->>'error' IS DISTINCT FROM 'MATRIX_NOT_FOUND' THEN RAISE EXCEPTION 'S04 matrix %',r; END IF;
 INSERT INTO pass VALUES ('S04 17 malformed, discontinuous, wrong-endpoint, unknown-edge and cost-mismatch sets refused; nothing stored');
END $$;

-- S05 inactive node, or a node outside the matrix snapshot, on the path is refused
DO $$ DECLARE m uuid:='bfab5c3e-b112-4ea9-b14f-7239f48dd9da'; r jsonb; BEGIN
 BEGIN
  SET LOCAL session_replication_role=replica;
  UPDATE public.road_network_nodes SET active_flag=false WHERE osm_node_id=1000;
  r:=pg_temp.store(m, public.test_star_paths(m));
  IF r->>'error' IS DISTINCT FROM 'ROUTE_PATH_REJECTED' THEN RAISE EXCEPTION 'S05 inactive %',r; END IF;
  UPDATE public.road_network_nodes SET active_flag=true, network_snapshot_id='OTHER' WHERE osm_node_id=1000;
  r:=pg_temp.store(m, public.test_star_paths(m));
  IF r->>'error' IS DISTINCT FROM 'ROUTE_PATH_REJECTED' THEN RAISE EXCEPTION 'S05 snapshot %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('S05 path through an inactive node or another network snapshot refused');
END $$;

-- S06 only the graph worker may store
DO $$ DECLARE m uuid:='bfab5c3e-b112-4ea9-b14f-7239f48dd9da'; r text; x text; BEGIN
 FOREACH x IN ARRAY ARRAY['authenticated','anon','service_role','geolock_planner','geolock_validator','geolock_route_resolver'] LOOP
  BEGIN
   EXECUTE format('SET LOCAL ROLE %I', x);
   PERFORM public.store_routing_matrix_paths(m, public.test_star_paths(m));
   RAISE EXCEPTION 'S06 % stored', x;
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RESET ROLE;
 END LOOP;
 IF has_table_privilege('authenticated','routing_private.matrix_arc_paths','SELECT')
 OR has_table_privilege('anon','routing_private.matrix_arc_paths','SELECT')
 OR has_function_privilege('geolock_graph_worker','public.get_my_route_geometry(uuid)','EXECUTE') THEN RAISE EXCEPTION 'S06 grants'; END IF;
 -- a graph-worker member that has switched to another role is refused by routing_private.worker
 BEGIN SET LOCAL ROLE geolock_planner; PERFORM public.store_routing_matrix_paths(m, public.test_star_paths(m)); RAISE EXCEPTION 'S06 other role';
 EXCEPTION WHEN insufficient_privilege OR raise_exception THEN IF SQLERRM NOT IN ('ROUTING_WORKER_ONLY') AND SQLERRM NOT LIKE 'permission denied%' THEN RAISE; END IF; END;
 RESET ROLE;
 INSERT INTO pass VALUES ('S06 store refused for authenticated, anon, service_role, planner, validator and resolver; path table unreadable by app roles');
END $$;

------------------------------------------------------------------ active route
-- A01 one-stop route: REMAINING depot->stop and RETURN, both VERIFIED with road points,
-- legs reproduce the matrix costs
DO $$ DECLARE s record; r jsonb; l jsonb; BEGIN
 SELECT * INTO s FROM R1;
 r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry',s.route_id);
 IF r->>'contract'<>'geolock.route-geometry.v1' OR r->>'geometry_status'<>'VERIFIED' OR pg_temp.statuses(r)<>'REMAINING:VERIFIED,RETURN:VERIFIED'
 OR r->>'route_id'<>s.route_id::text OR r->>'ngo_id'<>s.ngo_id::text THEN RAISE EXCEPTION 'A01 %',r; END IF;
 l:=r->'legs'->0;
 IF l->>'to_task_id'<>s.t1::text OR l->'from_task_id'<>'null' OR (l->>'distance_km')::numeric<>2 OR (l->>'travel_minutes')::numeric<>5
 OR l->'points'<>'[[3.01001,101.01001],[3.0105,101.0105],[3.01013,101.01013]]'::jsonb THEN RAISE EXCEPTION 'A01 leg %',l; END IF;
 IF r->'legs'->1->'points'<>'[[3.01013,101.01013],[3.0105,101.0105],[3.01001,101.01001]]'::jsonb THEN RAISE EXCEPTION 'A01 return'; END IF;
 INSERT INTO pass VALUES ('A01 one-stop active route: depot->pickup and return legs VERIFIED, 3 road points each, 2 km / 5 min = matrix');
END $$;

-- A02 the two-stop route with stop 1 collected: its claim is COMPLETED, so every leg touching it
-- is HIDDEN (no points, no distance); only the return from the in-progress stop is drawn.
DO $$ DECLARE s record; r jsonb; BEGIN
 SELECT * INTO s FROM R;
 r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry',s.route_id);
 IF pg_temp.statuses(r)<>'TRAVELLED:HIDDEN,REMAINING:HIDDEN,RETURN:VERIFIED' OR r->>'geometry_status'<>'PARTIAL' THEN RAISE EXCEPTION 'A02 %',r; END IF;
 IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'legs') l WHERE l->>'status'='HIDDEN' AND (l ? 'points' OR l ? 'distance_km' OR l ? 'travel_minutes')) THEN RAISE EXCEPTION 'A02 leak'; END IF;
 IF r->'legs'->1->>'from_task_id'<>s.t1::text OR r->'legs'->1->>'to_task_id'<>s.t2::text THEN RAISE EXCEPTION 'A02 order'; END IF;
 INSERT INTO pass VALUES ('A02 completed pickup stays private: travelled and next legs HIDDEN without points or costs; return VERIFIED');
END $$;

-- A03 the same route before any collection: depot->1->2->depot all VERIFIED, in exactly
-- the order of project_remaining, each leg equal to routing_private.arc
DO $$ DECLARE s record; r jsonb; pr jsonb; BEGIN
 SELECT * INTO s FROM R;
 BEGIN
  PERFORM pg_temp.reopen(s.t1);
  SET LOCAL session_replication_role=replica;
  UPDATE routing_private.items SET collected_at=NULL, consumed_at=NULL WHERE route_id=s.route_id AND task_id=s.t1;
  UPDATE public.pickup_tasks SET task_status='PLANNED' WHERE task_id=s.t1;
  SET LOCAL session_replication_role=origin;
  r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry',s.route_id);
  IF pg_temp.statuses(r)<>'REMAINING:VERIFIED,REMAINING:VERIFIED,RETURN:VERIFIED' OR r->>'geometry_status'<>'VERIFIED' THEN RAISE EXCEPTION 'A03 %',r; END IF;
  pr:=routing_private.project_remaining(s.route_id, clock_timestamp());
  IF (SELECT jsonb_agg(x->'task_id' ORDER BY o) FROM jsonb_array_elements(pr->'stops') WITH ORDINALITY q(x,o))
     <> (SELECT jsonb_agg(l->'to_task_id' ORDER BY (l->>'seq')::int) FROM jsonb_array_elements(r->'legs') l WHERE l->>'kind'='REMAINING') THEN
    RAISE EXCEPTION 'A03 order differs from project_remaining'; END IF;
  IF pg_temp.points(r)<>9 THEN RAISE EXCEPTION 'A03 points'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('A03 uncollected two-stop route: 3 VERIFIED legs in project_remaining order (9 road points)');
END $$;

-- A04 active route changes: a released (detached) or deferred remaining stop is skipped and
-- the depot connects straight to the next stop over its own stored all-pairs path
DO $$ DECLARE s record; r jsonb; x text; BEGIN
 SELECT * INTO s FROM R;
 FOREACH x IN ARRAY ARRAY['released','deferred'] LOOP
 BEGIN
  PERFORM pg_temp.reopen(s.t1); PERFORM pg_temp.reopen(s.t2);
  SET LOCAL session_replication_role=replica;
  UPDATE routing_private.items SET collected_at=NULL, consumed_at=NULL WHERE route_id=s.route_id AND task_id=s.t1;
  IF x='released' THEN
   UPDATE routing_private.items SET released_at=clock_timestamp() WHERE route_id=s.route_id AND task_id=s.t1;
  ELSE
   INSERT INTO routing_private.deferred_stops(route_id,task_id,claim_id,ngo_id,request_id,reason,status)
   VALUES (s.route_id,s.t1,(SELECT claim_id FROM public.pickup_tasks WHERE task_id=s.t1),s.ngo_id,gen_random_uuid(),'RECONCILIATION_REQUIRED','DEFERRED');
  END IF;
  SET LOCAL session_replication_role=origin;
  r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry',s.route_id);
  IF pg_temp.statuses(r)<>'REMAINING:VERIFIED,RETURN:VERIFIED' OR r->'legs'->0->>'to_task_id'<>s.t2::text
  OR r->'legs'->0->'points'->0<>'[3.01001,101.01001]' OR r->'legs'->0->'points'->-1<>'[3.01012,101.01012]' THEN RAISE EXCEPTION 'A04 % %',x,r; END IF;
  IF r::text LIKE '%'||s.t1||'%' OR r::text LIKE '%3.01011%' THEN RAISE EXCEPTION 'A04 % mentions removed stop',x; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 END LOOP;
 INSERT INTO pass VALUES ('A04 released and deferred stops leave the drawing; depot->next stop drawn from stored all-pairs path');
END $$;

-- A05 depot checkpoint after the last collection: travelled return to depot, remaining from depot
DO $$ DECLARE s record; r jsonb; BEGIN
 SELECT * INTO s FROM R;
 BEGIN
  PERFORM pg_temp.reopen(s.t1);
  SET LOCAL session_replication_role=replica;
  INSERT INTO public.audit_events(entity_type,entity_id,event_type,outcome,actor_user_id,details,occurred_at)
  SELECT 'ROUTE',s.route_id,'VEHICLE_AT_DEPOT_CHECKPOINT','SUCCESS',s.ngo_id,
         jsonb_build_object('depot',v.depot_road_node_id,'vehicle_version',v.vehicle_version::text),clock_timestamp()
    FROM routing_private.bindings b JOIN public.vehicles v USING(vehicle_id) WHERE b.route_id=s.route_id;
  SET LOCAL session_replication_role=origin;
  r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry',s.route_id);
  IF pg_temp.statuses(r)<>'TRAVELLED:VERIFIED,TRAVELLED:VERIFIED,REMAINING:VERIFIED,RETURN:VERIFIED' THEN RAISE EXCEPTION 'A05 %',r; END IF;
  IF r->'legs'->2->'from_task_id'<>'null' THEN RAISE EXCEPTION 'A05 origin'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('A05 after a depot checkpoint: travelled legs back to depot; remaining starts at the depot');
END $$;

-- A06 authorization and privacy of the active route read
DO $$ DECLARE s record; r jsonb; other uuid; BEGIN
 SELECT * INTO s FROM R1;
 other:=(SELECT ngo_id FROM R);
 r:=pg_temp.geo(other,'get_my_route_geometry',s.route_id);
 IF r->>'error'<>'OWNED_MANAGED_ROUTE_NOT_FOUND' THEN RAISE EXCEPTION 'A06 other %',r; END IF;
 r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry','00000000-0000-4000-8000-00000000beef');
 IF r->>'error'<>'OWNED_MANAGED_ROUTE_NOT_FOUND' THEN RAISE EXCEPTION 'A06 missing %',r; END IF;
 r:=pg_temp.geo(NULL,'get_my_route_geometry',s.route_id);
 IF r->>'error'<>'UNAUTHENTICATED' THEN RAISE EXCEPTION 'A06 anon uid %',r; END IF;
 r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry',s.route_id,'anon');
 IF r->>'error' NOT LIKE 'permission denied%' THEN RAISE EXCEPTION 'A06 anon role %',r; END IF;
 BEGIN
  UPDATE public.ngo_profiles SET active_flag=false WHERE user_id=s.ngo_id;
  r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry',s.route_id);
  IF r->>'error'<>'ACTIVE_NGO_ONLY' THEN RAISE EXCEPTION 'A06 inactive %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('A06 another NGO, unknown route, signed-out, anon role and inactive NGO refused');
END $$;

-- A07 every privacy gate hides the pickup legs (points, distance and duration all absent)
DO $$ DECLARE s record; r jsonb; c record; BEGIN
 SELECT * INTO s FROM R1;
 FOR c IN SELECT * FROM (VALUES
  ('lease expired',   'UPDATE public.claim_leases SET expires_at=clock_timestamp()-interval ''1 minute'' WHERE claim_id=(SELECT claim_id FROM public.pickup_tasks WHERE task_id=$1)'),
  ('lease released',  'UPDATE public.claim_leases SET lease_status=''RELEASED'' WHERE claim_id=(SELECT claim_id FROM public.pickup_tasks WHERE task_id=$1)'),
  ('claim released',  'UPDATE public.donation_claims SET claim_status=''RELEASED'' WHERE claim_id=(SELECT claim_id FROM public.pickup_tasks WHERE task_id=$1)'),
  ('claim completed', 'UPDATE public.donation_claims SET claim_status=''COMPLETED'' WHERE claim_id=(SELECT claim_id FROM public.pickup_tasks WHERE task_id=$1)'),
  ('listing hidden',  'UPDATE public.listings SET listing_status=''AVAILABLE'' WHERE listing_id=(SELECT listing_id FROM public.pickup_tasks WHERE task_id=$1)'),
  ('listing expired', 'UPDATE public.listings SET listing_expires_at=clock_timestamp()-interval ''1 minute'' WHERE listing_id=(SELECT listing_id FROM public.pickup_tasks WHERE task_id=$1)')) v(label, change) LOOP
  BEGIN
   SET LOCAL session_replication_role=replica;
   EXECUTE c.change USING s.t1;
   SET LOCAL session_replication_role=origin;
   r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry',s.route_id);
   IF pg_temp.statuses(r)<>'REMAINING:HIDDEN,RETURN:HIDDEN' OR pg_temp.points(r)<>0 OR r->>'geometry_status'<>'HIDDEN'
   OR r::text LIKE '%distance_km%' OR r::text LIKE '%3.01013%' THEN RAISE EXCEPTION 'A07 % %',c.label,r; END IF;
   RAISE SQLSTATE 'P0099';
  EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 END LOOP;
 INSERT INTO pass VALUES ('A07 expired/released lease, released/completed claim, hidden/expired listing: all pickup legs HIDDEN, no coordinates');
END $$;

-- A08 a route that is not authorized returns no legs at all
DO $$ DECLARE s record; r jsonb; c record; BEGIN
 SELECT * INTO s FROM R1;
 FOR c IN SELECT * FROM (VALUES
  ('binding closed', 'UPDATE routing_private.bindings SET closed_at=clock_timestamp() WHERE route_id=$1'),
  ('route cancelled', 'UPDATE public.pickup_routes SET route_status=''CANCELLED'' WHERE route_id=$1'),
  ('route completed', 'UPDATE public.pickup_routes SET route_status=''COMPLETED'' WHERE route_id=$1'),
  ('validation reference changed', 'UPDATE public.pickup_routes SET validation_reference=''x'' WHERE route_id=$1'),
  ('matrix reference changed', 'UPDATE public.pickup_routes SET matrix_id=gen_random_uuid()::text WHERE route_id=$1'),
  ('validation removed', 'DELETE FROM routing_private.validations WHERE candidate_id=(SELECT candidate_id FROM routing_private.bindings WHERE route_id=$1)')) v(label, change) LOOP
  BEGIN
   SET LOCAL session_replication_role=replica;
   EXECUTE c.change USING s.route_id;
   SET LOCAL session_replication_role=origin;
   r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry',s.route_id);
   IF r->>'geometry_status'<>'HIDDEN' OR r->'legs'<>'[]' THEN RAISE EXCEPTION 'A08 % %',c.label,r; END IF;
   RAISE SQLSTATE 'P0099';
  EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 END LOOP;
 INSERT INTO pass VALUES ('A08 closed, cancelled, completed, re-pointed or unvalidated route: no legs returned');
END $$;

------------------------------------------------------------------ drift
-- D01 graph drift after storage makes the affected legs UNAVAILABLE (never redrawn wrongly)
DO $$ DECLARE s record; r jsonb; c record; BEGIN
 SELECT * INTO s FROM R1;
 FOR c IN SELECT * FROM (VALUES
  ('edge cost changed', 'UPDATE public.road_network_edges SET road_km=1.2 WHERE source_node=1001 AND target_node=1000', 'REMAINING:UNAVAILABLE,RETURN:VERIFIED'),
  ('edge time changed', 'UPDATE public.road_network_edges SET travel_minutes=3 WHERE source_node=1000 AND target_node=1001', 'REMAINING:VERIFIED,RETURN:UNAVAILABLE'),
  ('edge removed', 'DELETE FROM public.road_network_edges WHERE source_node=1001 AND target_node=1000', 'REMAINING:UNAVAILABLE,RETURN:VERIFIED'),
  ('edge re-pointed', 'UPDATE public.road_network_edges SET target_node=999 WHERE source_node=1001 AND target_node=1000', 'REMAINING:UNAVAILABLE,RETURN:VERIFIED'),
  ('hub node deactivated', 'UPDATE public.road_network_nodes SET active_flag=false WHERE osm_node_id=1000', 'REMAINING:UNAVAILABLE,RETURN:UNAVAILABLE'),
  ('node moved to other snapshot', 'UPDATE public.road_network_nodes SET network_snapshot_id=''X'' WHERE osm_node_id=1013', 'REMAINING:UNAVAILABLE,RETURN:UNAVAILABLE'),
  ('active snapshot switched', 'UPDATE public.road_network_coverage SET network_snapshot_id=''OSM-OPS-NEXT''', 'REMAINING:UNAVAILABLE,RETURN:UNAVAILABLE'),
  ('stored path tampered', 'UPDATE routing_private.matrix_arc_paths SET edges_digest=''x'' WHERE from_node=''1001'' AND to_node=''1013''', 'REMAINING:UNAVAILABLE,RETURN:VERIFIED')) v(label, change, want) LOOP
  BEGIN
   SET LOCAL session_replication_role=replica;
   EXECUTE c.change;
   SET LOCAL session_replication_role=origin;
   r:=pg_temp.geo(s.ngo_id,'get_my_route_geometry',s.route_id);
   IF pg_temp.statuses(r)<>c.want THEN RAISE EXCEPTION 'D01 % %',c.label,r; END IF;
   IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'legs') l WHERE l->>'status'='UNAVAILABLE' AND (l ? 'points' OR l ? 'distance_km')) THEN RAISE EXCEPTION 'D01 % points',c.label; END IF;
   RAISE SQLSTATE 'P0099';
  EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 END LOOP;
 INSERT INTO pass VALUES ('D01 8 drift cases (edge cost/time/removal/re-point, node, snapshot, tamper): affected legs UNAVAILABLE, no points');
END $$;

------------------------------------------------------------------ compatibility
-- C01 route planned before this migration (matrix without paths): visible legs UNAVAILABLE
DO $$ DECLARE r jsonb; ngo uuid:='c23b5545-b260-452f-b910-a6c951dd1896'; BEGIN
 r:=pg_temp.geo(ngo,'get_my_route_geometry','00a04445-7960-4f6b-80e6-f4eb6518ae1a');
 IF r->>'geometry_status'<>'UNAVAILABLE' OR pg_temp.statuses(r)<>'REMAINING:UNAVAILABLE,RETURN:UNAVAILABLE' OR pg_temp.points(r)<>0 THEN RAISE EXCEPTION 'C01 %',r; END IF;
 r:=pg_temp.geo(ngo,'get_my_candidate_geometry','9a90cf35-eb85-40dd-a8d7-ab3160011011');
 IF r->>'geometry_status'<>'UNAVAILABLE' THEN RAISE EXCEPTION 'C01 candidate %',r; END IF;
 INSERT INTO pass VALUES ('C01 old route and old candidate without stored paths: UNAVAILABLE, no points (markers only)');
END $$;

-- C02 existing contracts unchanged: authorized route and candidate status reads are identical
-- apart from their server clocks
DO $$ DECLARE s record; BEGIN
 SELECT * INTO s FROM R1;
 IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
      WHERE n.nspname IN ('public','routing_private') AND p.proname IN ('get_my_authorized_route','get_my_route_candidate_status','store_routing_matrix','project_remaining','coord_location_allowed')
        AND md5(p.prosrc) IN (SELECT h FROM base_hashes))<>(SELECT count(*) FROM base_hashes) THEN RAISE EXCEPTION 'C02 base function changed'; END IF;
 INSERT INTO pass VALUES ('C02 get_my_authorized_route, get_my_route_candidate_status, store_routing_matrix, project_remaining, coord_location_allowed unchanged');
END $$;

------------------------------------------------------------------ proposed route
-- P01 candidate geometry: owner sees VERIFIED legs per vehicle route; others refused
DO $$ DECLARE s record; r jsonb; rt jsonb; BEGIN
 SELECT * INTO s FROM R1;
 r:=pg_temp.geo(s.ngo_id,'get_my_candidate_geometry',s.candidate_id);
 rt:=r->'routes'->0;
 IF r->>'contract'<>'geolock.candidate-geometry.v1' OR r->>'geometry_status'<>'VERIFIED' OR jsonb_array_length(r->'routes')<>1
 OR pg_temp.statuses(rt)<>'PLANNED:VERIFIED,RETURN:VERIFIED' OR rt->'legs'->0->>'to_task_id'<>s.t1::text
 OR rt->>'vehicle_id'<>(SELECT vehicle_id::text FROM routing_private.bindings WHERE route_id=s.route_id) THEN RAISE EXCEPTION 'P01 %',r; END IF;
 r:=pg_temp.geo((SELECT ngo_id FROM R),'get_my_candidate_geometry',s.candidate_id);
 IF r->>'error'<>'CANDIDATE_NOT_FOUND' THEN RAISE EXCEPTION 'P01 other %',r; END IF;
 r:=pg_temp.geo(s.ngo_id,'get_my_candidate_geometry',s.candidate_id,'anon');
 IF r->>'error' NOT LIKE 'permission denied%' THEN RAISE EXCEPTION 'P01 anon %',r; END IF;
 INSERT INTO pass VALUES ('P01 proposed route: owner gets VERIFIED PLANNED and RETURN legs per vehicle; other NGO and anon refused');
END $$;

-- P02 candidate privacy: a pickup no longer allowed (lease expired) hides both of its legs
DO $$ DECLARE s record; r jsonb; BEGIN
 SELECT * INTO s FROM R1;
 BEGIN
  SET LOCAL session_replication_role=replica;
  UPDATE public.claim_leases SET expires_at=clock_timestamp()-interval '1 minute' WHERE claim_id=(SELECT claim_id FROM public.pickup_tasks WHERE task_id=s.t1);
  SET LOCAL session_replication_role=origin;
  r:=pg_temp.geo(s.ngo_id,'get_my_candidate_geometry',s.candidate_id);
  IF pg_temp.statuses(r->'routes'->0)<>'PLANNED:HIDDEN,RETURN:HIDDEN' OR r::text LIKE '%points%' OR r::text LIKE '%3.01013%' THEN RAISE EXCEPTION 'P02 %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 -- two-stop candidate with stop 1's claim completed: the leg between them and to it are hidden
 r:=pg_temp.geo((SELECT ngo_id FROM R),'get_my_candidate_geometry',(SELECT candidate_id FROM R));
 IF pg_temp.statuses(r->'routes'->0)<>'PLANNED:HIDDEN,PLANNED:HIDDEN,RETURN:VERIFIED' OR r->>'geometry_status'<>'PARTIAL' THEN RAISE EXCEPTION 'P02 two %',r; END IF;
 INSERT INTO pass VALUES ('P02 proposed route privacy: legs to or from a pickup that is no longer allowed are HIDDEN');
END $$;

SELECT 'PASS '||name FROM pass;
