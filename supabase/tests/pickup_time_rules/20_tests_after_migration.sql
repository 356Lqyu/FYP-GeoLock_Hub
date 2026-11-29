-- Local-only tests for 20261129100000_pickup_time_rules.sql (disposable PG harness).
-- Every block raises on failure; ON_ERROR_STOP makes the run stop at the first one.
\set ON_ERROR_STOP 1
SET client_min_messages = notice;
BEGIN;

CREATE TEMP TABLE pt_pass(n serial, name text);
CREATE TEMP TABLE pt_fx AS SELECT
 -- Saturday 2026-10-24, cutoff 08:05 Asia/Kuala_Lumpur (00:05Z), horizon 240 min -> 12:05
 '2026-10-24T00:05:00Z'::timestamptz AS cut,
 (SELECT body FROM routing_private.policies WHERE policy_id='e2b7532f-e3b9-4107-948e-f20f08355b04') AS v2,
 (SELECT body FROM routing_private.policies WHERE body ? 'pickup_time_rule') AS v3,
 jsonb_build_object(
  'task',jsonb_build_object('task_id','11111111-1111-1111-1111-111111111111','claim_id','22222222-2222-2222-2222-222222222222','ngo_user_id','33333333-3333-3333-3333-333333333333',
         'task_status','CONFIRMED','created_at','2026-10-24T00:00:00Z','pickup_road_node_id','902','load_kg',12),
  'claim',jsonb_build_object('claim_id','22222222-2222-2222-2222-222222222222','ngo_user_id','33333333-3333-3333-3333-333333333333','claim_status','ACTIVE'),
  'lease',jsonb_build_object('lease_status','ACTIVE','issued_at','2026-10-24T00:00:00Z','expires_at','2026-10-25T06:00:00Z'),
  'listing',jsonb_build_object('listing_status','CLAIMED','source_type','HUB_BATCH','pickup_road_node_id','902','listing_weight_kg',12,'listing_expires_at',NULL),
  'batch',jsonb_build_object('batch_status','PUBLISHED','batch_donation_count',1,'batch_weight_kg',12,'hub_id','44444444-4444-4444-4444-444444444444'),
  'hub',jsonb_build_object('hub_id','44444444-4444-4444-4444-444444444444','road_node_id','902','latitude',3.1,'longitude',101.6,'active_flag',true,
         'operating_hours','{"sat":[{"open":"10:00","close":"11:00"}]}'::jsonb),
  'inventory',jsonb_build_array(jsonb_build_object('inventory_status','BATCHED','hub_id','44444444-4444-4444-4444-444444444444')),
  'donations',jsonb_build_array(jsonb_build_object('donation_status','CLAIMED','collection_path','HUB_COLLECTION','availability_start',NULL,'availability_end',NULL)),
  'has_route_assignment',false) AS hub_obs;
CREATE TEMP TABLE pt_direct AS SELECT
 jsonb_set(jsonb_set(jsonb_set(hub_obs - 'batch' - 'hub' - 'inventory','{listing,source_type}','"DIRECT_DONATION"'),
   '{donations}', jsonb_build_array(jsonb_build_object('donation_status','CLAIMED','collection_path','DIRECT_PICKUP','pickup_road_node_id','902',
      'availability_start',NULL,'availability_end',NULL))), '{listing,listing_expires_at}','null') AS d FROM pt_fx;

-- T01 objects, bodies and privileges --------------------------------------------------
DO $t$ BEGIN
 ASSERT (SELECT md5(prosrc) FROM pg_proc WHERE oid='routing_private.task_window(jsonb,timestamptz,jsonb)'::regprocedure)='3caefd2ac7388808a3f02cd43c0d3f8a';
 ASSERT (SELECT md5(prosrc) FROM pg_proc WHERE oid='routing_private.observe_task(uuid)'::regprocedure)='78d757fadbf50b20823117ca862e89ad';
 ASSERT (SELECT md5(prosrc) FROM pg_proc WHERE oid='routing_private.task_digest(jsonb)'::regprocedure)='16a0b0534c403a4f68b9bbda300ea1c1';
 ASSERT (SELECT prosrc LIKE '%''operating_hours'',h.operating_hours%' FROM pg_proc WHERE oid='routing_private.observe_task(uuid)'::regprocedure);
 ASSERT (SELECT prosecdef FROM pg_proc WHERE oid='routing_private.observe_task(uuid)'::regprocedure);
 ASSERT NOT has_function_privilege('anon','routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric)','EXECUTE');
 ASSERT NOT has_function_privilege('authenticated','routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric)','EXECUTE');
 ASSERT NOT has_function_privilege('authenticated','routing_private.restrict_to_pickup_hours(jsonb,jsonb)','EXECUTE');
 ASSERT NOT has_function_privilege('authenticated','routing_private.task_window(jsonb,timestamptz,jsonb)','EXECUTE');
 INSERT INTO pt_pass(name) VALUES ('T01 bodies as reviewed, helpers not executable by anon/authenticated');
END $t$;

-- T02 policy v3 = v2 + pickup_time_rule, digest = hash(body), newest -----------------------
DO $t$ DECLARE f record; BEGIN SELECT * INTO f FROM pt_fx;
 ASSERT (SELECT count(*) FROM routing_private.policies WHERE body ? 'pickup_time_rule')=1;
 ASSERT f.v3->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_1800';
 ASSERT (f.v3-'pickup_time_rule'-'policy_version')=(f.v2-'policy_version');
 ASSERT (f.v3->>'hub_service_minutes')::numeric=15 AND (f.v3->>'direct_service_minutes')::numeric=10 AND (f.v3->>'horizon_minutes')::numeric=240;
 ASSERT (SELECT digest=routing_private.hash(body) FROM routing_private.policies WHERE body ? 'pickup_time_rule');
 ASSERT (SELECT body ? 'pickup_time_rule' FROM routing_private.policies ORDER BY created_at DESC, policy_id LIMIT 1);
 ASSERT (SELECT digest FROM routing_private.policies WHERE policy_id='e2b7532f-e3b9-4107-948e-f20f08355b04')='042003b70b7d355fac866b8426d4214e74115473e1730724ac6f9a20d6bab73e';
 INSERT INTO pt_pass(name) VALUES ('T02 policy v3 row: v2 + rule only, 15/10 min service kept, digest valid, newest; v2 untouched');
END $t$;

-- T03 v1/v2 snapshots: task_window identical to the deployed body over a grid ------------
DO $t$ DECLARE n int; BEGIN
 WITH pol AS (SELECT body FROM routing_private.policies WHERE NOT body ? 'pickup_time_rule'),
 obs AS (SELECT hub_obs AS o FROM pt_fx UNION ALL SELECT d FROM pt_direct
         UNION ALL SELECT jsonb_set(hub_obs,'{hub,operating_hours}','{}') FROM pt_fx
         UNION ALL SELECT hub_obs-'hub' FROM pt_fx),
 var AS (SELECT o AS p FROM obs
         UNION ALL SELECT jsonb_set(o,'{listing,listing_expires_at}','"2026-10-24T02:00:00Z"') FROM obs
         UNION ALL SELECT jsonb_set(o,'{donations,0,availability_start}','"2026-10-24T03:00:00Z"') FROM obs
         UNION ALL SELECT jsonb_set(o,'{donations,0,availability_end}','"2026-10-24T01:00:00Z"') FROM obs),
 cuts AS (SELECT generate_series('2026-10-23T12:00Z'::timestamptz,'2026-10-25T12:00Z','97 minutes') c)
 SELECT count(*) INTO n FROM pol, var, cuts
 WHERE routing_private.task_window(p,c,pol.body) IS DISTINCT FROM pt_old.task_window(p,c,pol.body);
 ASSERT n=0, 'v1/v2 task_window changed in '||n||' cases';
 INSERT INTO pt_pass(name) VALUES ('T03 v1/v2 policies: task_window equals deployed body (2 policies x 16 observations x 30 cutoffs)');
END $t$;

-- T04 v3: hub hours applied; closed hub is not admissible --------------------------------
DO $t$ DECLARE f record; w jsonb; dd jsonb; BEGIN SELECT * INTO f FROM pt_fx; SELECT d INTO dd FROM pt_direct;
 w:=routing_private.task_window(f.hub_obs,f.cut,f.v3);
 ASSERT (w->>'start')::timestamptz='2026-10-24 10:00+08' AND (w->>'end')::timestamptz='2026-10-24 11:00+08' AND (w->>'service')::numeric=15, w::text;
 ASSERT routing_private.admissible(f.hub_obs,'33333333-3333-3333-3333-333333333333',f.cut,f.v3);
 -- closed on Saturday
 w:=routing_private.task_window(jsonb_set(f.hub_obs,'{hub,operating_hours}','{"mon":[{"open":"09:00","close":"17:00"}]}'),f.cut,f.v3);
 ASSERT w->>'end'=w->>'start', w::text;
 ASSERT NOT routing_private.admissible(jsonb_set(f.hub_obs,'{hub,operating_hours}','{"mon":[{"open":"09:00","close":"17:00"}]}'),'33333333-3333-3333-3333-333333333333',f.cut,f.v3);
 ASSERT routing_private.admissible(jsonb_set(f.hub_obs,'{hub,operating_hours}','{"mon":[{"open":"09:00","close":"17:00"}]}'),'33333333-3333-3333-3333-333333333333',f.cut,f.v2);
 -- invalid or missing hours => no window
 ASSERT NOT routing_private.admissible(jsonb_set(f.hub_obs,'{hub,operating_hours}','{"sat":[{"open":"11:00","close":"10:00"}]}'),'33333333-3333-3333-3333-333333333333',f.cut,f.v3);
 ASSERT NOT routing_private.admissible(f.hub_obs #- '{hub,operating_hours}','33333333-3333-3333-3333-333333333333',f.cut,f.v3);
 -- only 14 minutes left before closing: refused (15-minute hub service)
 ASSERT NOT routing_private.admissible(f.hub_obs,'33333333-3333-3333-3333-333333333333','2026-10-24 10:46+08',f.v3);
 ASSERT routing_private.admissible(f.hub_obs,'33333333-3333-3333-3333-333333333333','2026-10-24 10:45+08',f.v3);
 -- listing expiry cuts the hub interval
 w:=routing_private.task_window(jsonb_set(f.hub_obs,'{listing,listing_expires_at}','"2026-10-24T02:30:00Z"'),f.cut,f.v3);
 ASSERT (w->>'end')::timestamptz='2026-10-24 10:30+08', w::text;
 -- household: 09:00 to horizon end 12:05
 w:=routing_private.task_window(dd,f.cut,f.v3);
 ASSERT (w->>'start')::timestamptz='2026-10-24 09:00+08' AND (w->>'end')::timestamptz='2026-10-24 12:05+08' AND (w->>'service')::numeric=10, w::text;
 ASSERT routing_private.admissible(dd,'33333333-3333-3333-3333-333333333333',f.cut,f.v3);
 ASSERT routing_private.admissible(dd,'33333333-3333-3333-3333-333333333333','2026-10-24 17:50+08',f.v3);
 ASSERT NOT routing_private.admissible(dd,'33333333-3333-3333-3333-333333333333','2026-10-24 17:51+08',f.v3);
 -- after 18:00 the 240-min horizon (to 22:05) has no household hours at all
 ASSERT NOT routing_private.admissible(dd,'33333333-3333-3333-3333-333333333333','2026-10-24 18:05+08',f.v3);
 ASSERT routing_private.admissible(dd,'33333333-3333-3333-3333-333333333333','2026-10-24 18:05+08',f.v2);
 INSERT INTO pt_pass(name) VALUES ('T04 v3 windows: hub hours, closed day, invalid/missing hours, exact closing, listing expiry, household 09:00-18:00');
END $t$;

-- T05 per-task lease lower bound uses the (later) opening time -----------------------------
DO $t$ DECLARE f record; BEGIN SELECT * INTO f FROM pt_fx;
 -- lease expires 10:20 MYT: earliest completion 10:15 + margin 15 = 10:30 > expiry -> refused under v3 only
 ASSERT NOT routing_private.admissible(jsonb_set(f.hub_obs,'{lease,expires_at}','"2026-10-24T02:20:00Z"'),'33333333-3333-3333-3333-333333333333',f.cut,f.v3);
 ASSERT routing_private.admissible(jsonb_set(f.hub_obs,'{lease,expires_at}','"2026-10-24T02:20:00Z"'),'33333333-3333-3333-3333-333333333333',f.cut,f.v2);
 INSERT INTO pt_pass(name) VALUES ('T05 lease admission counts from the opening time under v3');
END $t$;

-- T06 task_digest: unchanged for existing observations; ignores captured hours ------------
DO $t$ DECLARE f record; dd jsonb; BEGIN SELECT * INTO f FROM pt_fx; SELECT d INTO dd FROM pt_direct;
 ASSERT routing_private.task_digest(f.hub_obs #- '{hub,operating_hours}')=pt_old.task_digest(f.hub_obs #- '{hub,operating_hours}');
 ASSERT routing_private.task_digest(f.hub_obs)=pt_old.task_digest(f.hub_obs #- '{hub,operating_hours}');
 ASSERT routing_private.task_digest(dd)=pt_old.task_digest(dd);
 ASSERT routing_private.task_digest(jsonb_set(f.hub_obs,'{hub,operating_hours}','{"sun":[{"open":"01:00","close":"02:00"}]}'))=routing_private.task_digest(f.hub_obs);
 ASSERT routing_private.task_digest(jsonb_set(f.hub_obs,'{task,load_kg}','13'))<>routing_private.task_digest(f.hub_obs);
 INSERT INTO pt_pass(name) VALUES ('T06 task_digest: old observations unchanged, new hub field ignored, other changes still detected');
END $t$;

-- T07 Start Route deadline uses the narrowed window (candidate_deadline) -----------------
-- Synthetic sealed rows; FK/immutability triggers are bypassed in this rolled-back test only.
SET LOCAL session_replication_role = replica;
DO $t$ DECLARE f record; s3 uuid:=gen_random_uuid(); s2 uuid:=gen_random_uuid(); m uuid:=gen_random_uuid(); r jsonb; mat jsonb; plan jsonb;
BEGIN SELECT * INTO f FROM pt_fx;
 mat:='{"node_order":["901","902"],"arc_status":[["AVAILABLE","AVAILABLE"],["AVAILABLE","AVAILABLE"]],"distance_km":[[0,3],[3,0]],"travel_minutes":[[0,10],[10,0]]}';
 INSERT INTO routing_private.matrices(matrix_id,request_id,graph_id,body,digest) VALUES (m,gen_random_uuid(),gen_random_uuid(),mat,'x');
 plan:=jsonb_build_object('plan',jsonb_build_object('routes',jsonb_build_array(jsonb_build_object('start_node_id','901','end_node_id','901',
        'stops',jsonb_build_array(jsonb_build_object('task_id','11111111-1111-1111-1111-111111111111','road_node_id','902'))))));
 INSERT INTO routing_private.snapshots VALUES (s3,'33333333-3333-3333-3333-333333333333',gen_random_uuid(),(SELECT policy_id FROM routing_private.policies WHERE body ? 'pickup_time_rule'),'2026-10-24T02:00:00Z',
   jsonb_build_object('policy',f.v3,'observations',jsonb_build_array(f.hub_obs)),'x',m,'2026-10-24T02:00:00Z');
 INSERT INTO routing_private.snapshots VALUES (s2,'33333333-3333-3333-3333-333333333333',gen_random_uuid(),'e2b7532f-e3b9-4107-948e-f20f08355b04','2026-10-24T02:00:00Z',
   jsonb_build_object('policy',f.v2,'observations',jsonb_build_array(f.hub_obs)),'x',m,'2026-10-24T02:00:00Z');
 INSERT INTO routing_private.candidates(candidate_id,request_id,snapshot_id,body,digest) VALUES ('55555555-5555-5555-5555-555555555553',gen_random_uuid(),s3,plan,'x'),
   ('55555555-5555-5555-5555-555555555552',gen_random_uuid(),s2,plan,'x');
 r:=routing_private.candidate_deadline('55555555-5555-5555-5555-555555555553');
 -- cutoff 10:00 MYT; hub closes 11:00; travel 10 + service 15 -> latest departure 10:35
 ASSERT r->>'deadline_reason'='SERVICE_WINDOW' AND (r->>'effective_deadline')::timestamptz='2026-10-24 10:35+08', r::text;
 r:=routing_private.candidate_deadline('55555555-5555-5555-5555-555555555552');
 ASSERT r->>'deadline_reason'<>'SERVICE_WINDOW' OR (r->>'effective_deadline')::timestamptz>'2026-10-24 10:35+08', r::text;
 INSERT INTO pt_pass(name) VALUES ('T07 Start Route deadline: v3 latest departure 10:35 for an 11:00 hub closing; v2 unchanged');
END $t$;
SET LOCAL session_replication_role = origin;

SELECT n, 'PASS '||name FROM pt_pass ORDER BY n;
ROLLBACK;
