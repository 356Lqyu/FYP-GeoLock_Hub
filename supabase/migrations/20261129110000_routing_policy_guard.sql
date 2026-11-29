-- =====================================================================================
-- Routing policy guard. Target: NEW KLSEL ppwmdsyoesvhgmqiaoxa only.
-- Apply AFTER 20261129100000_pickup_time_rules.sql (checked below).
--
-- One change: public.begin_my_routing_snapshot refuses a NEW snapshot request whose
-- p_policy is not the active policy, i.e. the newest routing_private.policies row by
-- (created_at DESC, policy_id), the same row get_my_routing_overview returns to the app.
-- Error: ROUTING_POLICY_SUPERSEDED.
--
-- Unchanged: an existing request_id still replays its stored snapshot (the replay branch runs
-- before the guard), and sealed snapshots, validated candidates, authorisation, dispatch and
-- in-progress routes never call this function, so v1/v2 work continues unchanged. Signature,
-- owner, SECURITY DEFINER, settings and grants are verified unchanged.
-- Rollback: supabase/tests/pickup_time_rules/20261129110000_routing_policy_guard.rollback.sql
-- =====================================================================================

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $guard$
DECLARE v text;
BEGIN
  SELECT md5(replace(prosrc,chr(13),'')) INTO v FROM pg_proc WHERE oid = to_regprocedure('public.begin_my_routing_snapshot(uuid,uuid,uuid[])');
  IF v IS NULL THEN RAISE EXCEPTION 'POLICY_GUARD_BASELINE_MISSING'; END IF;
  IF v = '0a52d0f20237a7e0ab41bf813a436b60' THEN RAISE EXCEPTION 'POLICY_GUARD_ALREADY_APPLIED'; END IF;
  IF v <> 'cf8f19836bd466eb657de0eeca029557' THEN RAISE EXCEPTION 'POLICY_GUARD_BASELINE_CHANGED: %', v; END IF;
  -- Ordering: only after 20261129100000_pickup_time_rules.sql has activated policy v3.
  IF to_regprocedure('routing_private.permitted_pickup_interval(jsonb,timestamp with time zone,timestamp with time zone,numeric)') IS NULL
  OR NOT (SELECT body ? 'pickup_time_rule' FROM routing_private.policies ORDER BY created_at DESC, policy_id LIMIT 1)
  THEN RAISE EXCEPTION 'POLICY_GUARD_REQUIRES_PICKUP_TIME_RULES_FIRST'; END IF;
  CREATE TEMP TABLE geolock_begin_before ON COMMIT DROP AS
    SELECT proowner, prosecdef, provolatile, proconfig::text AS cfg, coalesce(proacl::text,'default') AS acl,
           pg_get_function_arguments(oid) AS args, pg_get_function_result(oid) AS res
    FROM pg_proc WHERE oid = 'public.begin_my_routing_snapshot(uuid,uuid,uuid[])'::regprocedure;
END $guard$;

CREATE OR REPLACE FUNCTION public.begin_my_routing_snapshot(p_request uuid, p_policy uuid, p_vehicle_ids uuid[] DEFAULT NULL::uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
DECLARE ngo uuid:=fleet_private.require_ngo(); old routing_private.snapshots%rowtype; raw jsonb; pol jsonb; cut timestamptz:=statement_timestamp(); id uuid;
BEGIN
 PERFORM fleet_private.require_depot(ngo);
 IF p_vehicle_ids IS NOT NULL THEN
  IF cardinality(p_vehicle_ids)>20 OR cardinality(p_vehicle_ids)<>(SELECT count(DISTINCT x) FROM unnest(p_vehicle_ids) x)
  OR EXISTS(SELECT 1 FROM unnest(p_vehicle_ids) x WHERE x IS NULL OR NOT EXISTS(SELECT 1 FROM public.vehicles v WHERE v.vehicle_id=x AND v.ngo_user_id=ngo))
  THEN RAISE EXCEPTION 'INVALID_OWNED_VEHICLE_SELECTION'; END IF;
  SELECT array_agg(x ORDER BY x) INTO p_vehicle_ids FROM unnest(p_vehicle_ids) x;
  p_vehicle_ids:=coalesce(p_vehicle_ids,ARRAY[]::uuid[]);
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-ngo:'||ngo::text,0));
 SELECT * INTO old FROM routing_private.snapshots WHERE ngo_id=ngo AND request_id=p_request;
 IF FOUND THEN IF old.policy_id IS DISTINCT FROM p_policy OR old.body->'selected_vehicle_ids' IS DISTINCT FROM coalesce(to_jsonb(p_vehicle_ids),'null'::jsonb) THEN RAISE EXCEPTION 'REQUEST_CONFLICT'; END IF; RETURN routing_private.coord_snapshot_for_client(to_jsonb(old)); END IF;
 SELECT body INTO STRICT pol FROM routing_private.policies WHERE policy_id=p_policy;
 -- A NEW snapshot must use the active policy: the newest row, exactly as get_my_routing_overview
 -- selects it. Replays of an existing request returned above, so sealed v1/v2 snapshots,
 -- their candidates and routes are unaffected.
 IF p_policy IS DISTINCT FROM (SELECT policy_id FROM routing_private.policies ORDER BY created_at DESC,policy_id LIMIT 1)
 THEN RAISE EXCEPTION 'ROUTING_POLICY_SUPERSEDED'; END IF;
 IF p_request IS NULL THEN RAISE EXCEPTION 'REQUEST_REQUIRED'; END IF;
 SELECT jsonb_build_object('ngo',routing_private.ngo_observation(ngo),'policy',pol,'selected_vehicle_ids',p_vehicle_ids,
 'observations',coalesce((SELECT jsonb_agg(routing_private.observe_task(task_id) ORDER BY task_id) FROM public.pickup_tasks WHERE ngo_user_id=ngo AND task_status='CONFIRMED'),'[]'),
 'vehicles',coalesce((SELECT jsonb_agg(to_jsonb(v)-'registration_payload' ORDER BY vehicle_id) FROM public.vehicles v WHERE ngo_user_id=ngo AND (p_vehicle_ids IS NULL OR vehicle_id=ANY(p_vehicle_ids)) AND active_flag AND available_for_planning AND NOT fleet_private.vehicle_has_hold(vehicle_id)),'[]')) INTO raw;
 IF jsonb_array_length(raw->'observations')>100 THEN RAISE EXCEPTION 'PLANNING_SCOPE_TOO_LARGE'; END IF;
 INSERT INTO routing_private.snapshots(ngo_id,request_id,policy_id,cutoff,body,digest) VALUES(ngo,p_request,p_policy,cut,raw,routing_private.hash(raw)) RETURNING snapshot_id INTO id;
 RETURN (SELECT routing_private.coord_snapshot_for_client(to_jsonb(s)) FROM routing_private.snapshots s WHERE snapshot_id=id);
END $function$;

DO $verify$
BEGIN
  IF (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc WHERE oid='public.begin_my_routing_snapshot(uuid,uuid,uuid[])'::regprocedure) <> '0a52d0f20237a7e0ab41bf813a436b60'
  THEN RAISE EXCEPTION 'POLICY_GUARD_BODY_NOT_AS_REVIEWED'; END IF;
  IF EXISTS (SELECT proowner, prosecdef, provolatile, proconfig::text, coalesce(proacl::text,'default'),
                    pg_get_function_arguments(oid), pg_get_function_result(oid)
             FROM pg_proc WHERE oid='public.begin_my_routing_snapshot(uuid,uuid,uuid[])'::regprocedure
             EXCEPT SELECT * FROM geolock_begin_before)
  THEN RAISE EXCEPTION 'POLICY_GUARD_SIGNATURE_SECURITY_OR_GRANTS_CHANGED'; END IF;
END $verify$;

COMMIT;
