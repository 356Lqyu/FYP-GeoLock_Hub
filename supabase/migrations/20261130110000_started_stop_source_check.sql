-- GeoLock Hub: started stops are no longer reported as SOURCE_STALE because of their own
-- dispatch (local implementation, not deployed).
--
-- Problem: routing_private.project_remaining compares every remaining stop with the
-- digest saved at planning time. Start Route / start_pickup move the stop's donations
-- CLAIMED -> PICKUP_IN_PROGRESS (and the donation trigger bumps updated_at), so the
-- stop that is being picked up is always reported stale. The NGO route read then shows
-- "This donation or claim changed after planning. Remove it from the route to
-- continue." on every started stop, although nothing changed and removal is refused
-- (STOP_ALREADY_STARTED).
--
-- Change: for a started (dispatched) stop only, the comparison accepts exactly that
-- transition, and only while each donation row is still the version written by the
-- dispatch transaction (xmin = items.dispatch_xid); any later write, including a
-- timestamp-only update, keeps the stop stale. Every other planned field is still
-- compared. Unstarted stops, lease,
-- pickup-window and return checks, check_remaining, Start Route, start_pickup,
-- complete_pickup, detach/defer/reconciliation RPCs and routing policy v3 are unchanged.
--
-- Changes: new helpers routing_private.dispatched_observation(jsonb,jsonb) (IMMUTABLE)
-- and routing_private.dispatch_untouched(jsonb,xid8) (STABLE, read only);
-- routing_private.project_remaining: one statement (the stale test).
-- Rollback: supabase/tests/started_stop_source_check/20261130110000_started_stop_source_check.rollback.sql
BEGIN;

DO $guard$
BEGIN
  IF to_regprocedure('routing_private.dispatched_observation(jsonb,jsonb)') IS NOT NULL
  OR to_regprocedure('routing_private.dispatch_untouched(jsonb,xid8)') IS NOT NULL THEN
    RAISE EXCEPTION 'STARTED_STOP_SOURCE_CHECK_ALREADY_APPLIED';
  END IF;
  -- Reviewed deployed bodies (CR characters removed; NEW KLSEL stores CRLF).
  IF md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure),chr(13),''))
       <> 'dd7acd39ccf76a08136b47f765813497'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.task_digest(jsonb)'::regprocedure),chr(13),''))
       <> '16a0b0534c403a4f68b9bbda300ea1c1'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.observe_task(uuid)'::regprocedure),chr(13),''))
       <> '78d757fadbf50b20823117ca862e89ad'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.snapshot_task(jsonb,uuid)'::regprocedure),chr(13),''))
       <> '61704ef635b841fe02fff0118a196aef' THEN
    RAISE EXCEPTION 'STARTED_STOP_SOURCE_CHECK_UNEXPECTED_BASE: project_remaining, task_digest, observe_task or snapshot_task differs from the reviewed version';
  END IF;
  IF (SELECT data_type FROM information_schema.columns WHERE table_schema='routing_private' AND table_name='items' AND column_name='dispatch_xid')
     IS DISTINCT FROM 'xid8' THEN
    RAISE EXCEPTION 'STARTED_STOP_SOURCE_CHECK_UNEXPECTED_BASE: routing_private.items.dispatch_xid is not xid8';
  END IF;
END $guard$;

CREATE FUNCTION routing_private.dispatched_observation(p_obs jsonb, p_snap jsonb)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
-- The observation a dispatched stop is expected to have, expressed in the terms of
-- its planning snapshot: for each donation that made exactly the dispatch
-- transition (planned CLAIMED, now PICKUP_IN_PROGRESS, same donation_id) the
-- planned donation_status and updated_at are put back. Nothing else is touched, so
-- any other change (weight, location, availability, membership, listing, claim,
-- lease, batch, hub, inventory) still changes the digest. Only applies while the
-- task is DISPATCHED; otherwise the observation is returned unchanged.
 SELECT CASE WHEN p_snap IS NULL OR p_obs->'task'->>'task_status' IS DISTINCT FROM 'DISPATCHED'
               OR jsonb_typeof(p_obs->'donations') IS DISTINCT FROM 'array'
   THEN p_obs
   ELSE jsonb_set(p_obs,'{donations}',(
     SELECT coalesce(jsonb_agg(CASE
       WHEN sd.v IS NOT NULL AND sd.v->>'donation_status'='CLAIMED' AND cd.v->>'donation_status'='PICKUP_IN_PROGRESS'
       THEN cd.v||jsonb_build_object('donation_status',sd.v->'donation_status','updated_at',sd.v->'updated_at')
       ELSE cd.v END ORDER BY cd.n),'[]'::jsonb)
     FROM jsonb_array_elements(p_obs->'donations') WITH ORDINALITY cd(v,n)
     LEFT JOIN LATERAL (SELECT x.v FROM jsonb_array_elements(p_snap->'donations') x(v)
       WHERE x.v->>'donation_id'=cd.v->>'donation_id' LIMIT 1) sd ON true))
 END
$function$;

REVOKE ALL ON FUNCTION routing_private.dispatched_observation(jsonb,jsonb) FROM PUBLIC;
DO $r$ DECLARE r text; BEGIN
 FOREACH r IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname=r) THEN
   EXECUTE format('REVOKE ALL ON FUNCTION routing_private.dispatched_observation(jsonb,jsonb) FROM %I',r);
  END IF;
 END LOOP;
END $r$;

CREATE FUNCTION routing_private.dispatch_untouched(p_obs jsonb, p_dispatch xid8)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
-- True only when every donation of the observed stop still is the row version that
-- the dispatch transaction wrote: its xmin equals the (32-bit) transaction id saved
-- in routing_private.items.dispatch_xid by authorize_and_start_my_route / start_pickup.
-- A later UPDATE of the donation (any column, including a timestamp-only update)
-- creates a new row version with a different xmin, so the dispatch normalisation is
-- then not applied and the stop stays SOURCE_STALE. Row locks do not change xmin.
-- Missing dispatch id, missing donations or an unknown donation: false (fail closed).
 SELECT p_dispatch IS NOT NULL
   AND jsonb_typeof(p_obs->'donations')='array'
   AND jsonb_array_length(p_obs->'donations')>0
   AND NOT EXISTS(
     SELECT 1 FROM jsonb_array_elements(p_obs->'donations') o(v)
     LEFT JOIN public.donations d ON d.donation_id=(o.v->>'donation_id')::uuid
     WHERE d.donation_id IS NULL
        OR d.xmin::text IS DISTINCT FROM ((p_dispatch::text::numeric % 4294967296)::bigint)::text)
$function$;

REVOKE ALL ON FUNCTION routing_private.dispatch_untouched(jsonb,xid8) FROM PUBLIC;
DO $r$ DECLARE r text; BEGIN
 FOREACH r IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname=r) THEN
   EXECUTE format('REVOKE ALL ON FUNCTION routing_private.dispatch_untouched(jsonb,xid8) FROM %I',r);
  END IF;
 END LOOP;
END $r$;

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
  -- A started stop is compared with the state its own dispatch produced: the
  -- CLAIMED -> PICKUP_IN_PROGRESS donation transition (and its updated_at) is
  -- expected, but only while every donation row is still the version written by
  -- the dispatch transaction (items.dispatch_xid). Any later write, even one that
  -- only bumps updated_at, keeps the strict comparison. Every other planned field
  -- must still match. Unstarted stops are compared exactly as before.
  stale:=routing_private.task_digest(CASE WHEN i.consumed_at IS NOT NULL
       AND routing_private.dispatch_untouched(obs,i.dispatch_xid)
     THEN routing_private.dispatched_observation(obs,routing_private.snapshot_task(s.body,i.task_id))
     ELSE obs END) IS DISTINCT FROM i.observation_digest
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

DO $check$
BEGIN
  IF (SELECT proacl::text FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure)
       IS DISTINCT FROM '{postgres=X/postgres}'
  OR NOT (SELECT prosecdef FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure)
  OR (SELECT provolatile FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure)<>'s' THEN
    RAISE EXCEPTION 'STARTED_STOP_SOURCE_CHECK_ATTRIBUTES_UNEXPECTED';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated')
     AND (has_function_privilege('authenticated','routing_private.dispatched_observation(jsonb,jsonb)','EXECUTE')
       OR has_function_privilege('authenticated','routing_private.dispatch_untouched(jsonb,xid8)','EXECUTE')) THEN
    RAISE EXCEPTION 'STARTED_STOP_SOURCE_CHECK_GRANTS_UNEXPECTED';
  END IF;
END $check$;

COMMIT;
