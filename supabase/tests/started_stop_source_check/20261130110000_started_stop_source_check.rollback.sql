-- Rollback for 20261130110000_started_stop_source_check.sql: restores the reviewed
-- routing_private.project_remaining body (md5 dd7acd39... with CR removed) and drops
-- routing_private.dispatched_observation and routing_private.dispatch_untouched.
-- Refuses if the migration is not applied or
-- project_remaining has changed since.
BEGIN;
DO $guard$
BEGIN
  IF to_regprocedure('routing_private.dispatched_observation(jsonb,jsonb)') IS NULL
  OR to_regprocedure('routing_private.dispatch_untouched(jsonb,xid8)') IS NULL THEN
    RAISE EXCEPTION 'STARTED_STOP_SOURCE_CHECK_ROLLBACK_NOT_APPLIED';
  END IF;
  IF md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure),chr(13),''))
       <> 'f9e860af1f94d09a3e3c3b958b7639eb' THEN
    RAISE EXCEPTION 'STARTED_STOP_SOURCE_CHECK_ROLLBACK_UNEXPECTED_BODY';
  END IF;
END $guard$;

CREATE OR REPLACE FUNCTION routing_private.project_remaining(p_route uuid, p_now timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
DECLARE b routing_private.bindings%rowtype; s routing_private.snapshots%rowtype; m jsonb; pol jsonb; v public.vehicles%rowtype;
 per_task boolean; margin interval; i record; obs jsonb; win jsonb; node text; at_time timestamptz; arrive timestamptz; done timestamptz;
 origin timestamptz; finish timestamptz; lease_at timestamptz; stale boolean; ok boolean; reason text; stops jsonb:='[]'; all_ok boolean:=true;
 ret_ok boolean; lease_ok boolean:=true;
BEGIN
 SELECT * INTO b FROM routing_private.bindings WHERE route_id=p_route;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT sn.* INTO STRICT s FROM routing_private.candidates c JOIN routing_private.snapshots sn USING(snapshot_id) WHERE c.candidate_id=b.candidate_id;
 SELECT body INTO STRICT m FROM routing_private.matrices WHERE matrix_id=s.matrix_id;
 pol:=s.body->'policy'; per_task:=routing_private.per_task_lease(pol);
 margin:=make_interval(secs=>((pol->>'dispatch_margin_minutes')::numeric*60)::double precision);
 SELECT * INTO STRICT v FROM public.vehicles WHERE vehicle_id=b.vehicle_id;
 node:=v.depot_road_node_id;
 SELECT t.pickup_road_node_id INTO node FROM routing_private.items x JOIN public.pickup_tasks t USING(task_id)
 WHERE x.route_id=p_route AND x.collected_at IS NOT NULL ORDER BY ordinal DESC LIMIT 1;
 node:=coalesce(node,v.depot_road_node_id);
 IF routing_private.coord_checkpoint(p_route)>coalesce((SELECT max(collected_at) FROM routing_private.items WHERE route_id=p_route),'-infinity') THEN node:=v.depot_road_node_id; END IF;
 at_time:=p_now; origin:=coalesce(b.started_at,p_now);
 FOR i IN SELECT x.* FROM routing_private.items x WHERE x.route_id=p_route AND x.released_at IS NULL AND x.collected_at IS NULL
   AND NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=x.route_id AND d.task_id=x.task_id AND d.status='DEFERRED') ORDER BY x.ordinal LOOP
  obs:=routing_private.observe_task(i.task_id);
  stale:=routing_private.task_digest(obs) IS DISTINCT FROM i.observation_digest
   OR NOT EXISTS(SELECT 1 FROM public.active_task_route_assignments WHERE task_id=i.task_id AND route_id=p_route);
  win:=routing_private.task_window(obs,s.cutoff,pol);
  IF i.consumed_at IS NOT NULL THEN
   -- Pickup in progress: expected completion from its actual dispatch time,
   -- never earlier than now. (check_remaining never reaches this: it refuses
   -- while a pickup is unresolved, so dispatch always projects from now.)
   arrive:=i.consumed_at+make_interval(secs=>((routing_private.arc(m,node,obs->'task'->>'pickup_road_node_id')->>'minutes')::numeric*60)::double precision);
   done:=greatest(greatest(arrive,(win->>'start')::timestamptz)+make_interval(secs=>((win->>'service')::numeric*60)::double precision),p_now);
  ELSE
   arrive:=at_time+make_interval(secs=>((routing_private.arc(m,node,obs->'task'->>'pickup_road_node_id')->>'minutes')::numeric*60)::double precision);
   done:=greatest(arrive,(win->>'start')::timestamptz)+make_interval(secs=>((win->>'service')::numeric*60)::double precision);
  END IF;
  lease_at:=(obs->'lease'->>'expires_at')::timestamptz;
  reason:=CASE WHEN stale THEN 'SOURCE_STALE'
   WHEN done>(win->>'end')::timestamptz THEN 'SERVICE_WINDOW'
   WHEN per_task AND done+margin>=lease_at THEN 'LEASE'
   WHEN NOT per_task AND lease_at<=done THEN 'LEASE' END;
  ok:=reason IS NULL OR reason='SOURCE_STALE';
  all_ok:=all_ok AND reason IS NULL;
  stops:=stops||jsonb_build_array(jsonb_build_object('task_id',i.task_id,'ordinal',i.ordinal,
   'task_status',obs->'task'->>'task_status','started',i.consumed_at IS NOT NULL,
   'projected_arrival',arrive,'projected_completion',done,'window_end',(win->>'end')::timestamptz,
   'lease_expires_at',lease_at,'lease_deadline',CASE WHEN per_task THEN lease_at-margin ELSE lease_at END,
   'stale',stale,'feasible',ok,'reason',reason));
  at_time:=done; node:=obs->'task'->>'pickup_road_node_id';
 END LOOP;
 finish:=at_time+make_interval(secs=>((routing_private.arc(m,node,v.depot_road_node_id)->>'minutes')::numeric*60)::double precision);
 IF NOT per_task THEN
  lease_ok:=NOT EXISTS(SELECT 1 FROM routing_private.items x JOIN public.pickup_tasks t USING(task_id) JOIN public.claim_leases le USING(claim_id)
   WHERE x.route_id=p_route AND x.released_at IS NULL AND x.collected_at IS NULL AND NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=x.route_id AND d.task_id=x.task_id AND d.status='DEFERRED')
   AND le.expires_at<=finish+margin);
 END IF;
 ret_ok:=finish<=origin+make_interval(secs=>(v.max_route_duration_min*60)::double precision)
  AND finish<=s.cutoff+make_interval(secs=>((pol->>'horizon_minutes')::numeric*60)::double precision) AND lease_ok;
 RETURN jsonb_build_object('route_id',p_route,'projected_at',p_now,'lease_policy',CASE WHEN per_task THEN 'PER_TASK_SERVICE_COMPLETION' ELSE 'WHOLE_HORIZON' END,
  'margin_minutes',(pol->>'dispatch_margin_minutes')::numeric,'stops',stops,'projected_return',finish,
  'return_limit',least(origin+make_interval(secs=>(v.max_route_duration_min*60)::double precision),s.cutoff+make_interval(secs=>((pol->>'horizon_minutes')::numeric*60)::double precision)),
  'return_feasible',ret_ok,'feasible',all_ok AND ret_ok);
END $function$;

DROP FUNCTION routing_private.dispatch_untouched(jsonb,xid8);
DROP FUNCTION routing_private.dispatched_observation(jsonb,jsonb);

DO $check$
BEGIN
  IF md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure),chr(13),''))
       <> 'dd7acd39ccf76a08136b47f765813497'
  OR (SELECT proacl::text FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure)
       IS DISTINCT FROM '{postgres=X/postgres}' THEN
    RAISE EXCEPTION 'STARTED_STOP_SOURCE_CHECK_ROLLBACK_FAILED';
  END IF;
END $check$;
COMMIT;
