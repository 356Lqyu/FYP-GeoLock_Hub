-- =====================================================================================
-- Pickup-time rules for route planning. Target: NEW KLSEL ppwmdsyoesvhgmqiaoxa only.
--   HUB_BATCH pickups must finish within one of the hub's operating intervals;
--   DIRECT_DONATION (household) pickups must finish within 09:00-18:00 Asia/Kuala_Lumpur.
-- Service durations are unchanged (policy: 15 min hub batch, 10 min household).
--
-- Changes (nothing else):
--   1 routing_private.permitted_pickup_interval  NEW  earliest permitted interval that fits
--   2 routing_private.restrict_to_pickup_hours   NEW  narrows a task window to that interval
--   3 routing_private.task_window                 REPLACED  applies 2 ONLY when the snapshot's
--       policy has pickup_time_rule = HUB_OPERATING_HOURS_DIRECT_0900_1800; otherwise the
--       deployed expression is returned byte-for-byte (policy v1/v2 snapshots and routes keep
--       their behaviour). task_window feeds admission, Start Route, the start deadline,
--       dispatch re-checks and remaining-route projection, so all of them apply the rule.
--   4 routing_private.observe_task               REPLACED  the hub object also carries
--       operating_hours, so new snapshots capture the hours used for planning.
--   5 routing_private.task_digest                REPLACED  ignores hub.operating_hours, so
--       every existing observation digest (stored route items, sealed snapshots) is unchanged.
--   6 routing_private.policies                   one new row, policy v3 = v2 + pickup_time_rule.
--       New snapshots use it (get_my_routing_overview hands the newest policy to the app).
--
-- Limitation (accepted): the window is the EARLIEST permitted interval inside the 240-minute
-- horizon that can hold the whole service. A later interval in the same horizon is not
-- considered, so a pickup may be left unplanned; it is never planned outside opening hours.
-- Hub hours are taken from the snapshot; a later change to the hours does not alter a sealed
-- snapshot's windows.
-- Rollback: supabase/tests/pickup_time_rules/20261129100000_pickup_time_rules.rollback.sql
-- =====================================================================================

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $policy_guard$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM routing_private.policies WHERE policy_id='e2b7532f-e3b9-4107-948e-f20f08355b04' AND digest='042003b70b7d355fac866b8426d4214e74115473e1730724ac6f9a20d6bab73e')
  THEN RAISE EXCEPTION 'PICKUP_HOURS_POLICY_V2_MISSING_OR_CHANGED'; END IF;
  IF EXISTS (SELECT 1 FROM routing_private.policies WHERE body ? 'pickup_time_rule')
  THEN RAISE EXCEPTION 'PICKUP_HOURS_POLICY_ALREADY_PRESENT'; END IF;
  IF (SELECT policy_id FROM routing_private.policies ORDER BY created_at DESC, policy_id LIMIT 1) <> 'e2b7532f-e3b9-4107-948e-f20f08355b04'
  THEN RAISE EXCEPTION 'PICKUP_HOURS_NEWEST_POLICY_IS_NOT_V2'; END IF;
END $policy_guard$;

DO $guard$
DECLARE v text; k text; fns jsonb := '{"routing_private.task_window(jsonb,timestamp with time zone,jsonb)":["82362da140f544be5d5ca5c622183fbb","3caefd2ac7388808a3f02cd43c0d3f8a"],
 "routing_private.observe_task(uuid)":["53f058161125f26980f65303d45dccc1","78d757fadbf50b20823117ca862e89ad"],
 "routing_private.task_digest(jsonb)":["e28f2dba4773bbbe8e32a700047e6f6e","16a0b0534c403a4f68b9bbda300ea1c1"]}';
BEGIN
  FOR k IN SELECT jsonb_object_keys(fns) LOOP
    SELECT md5(replace(prosrc,chr(13),'')) INTO v FROM pg_proc WHERE oid = to_regprocedure(k);
    IF v IS NULL THEN RAISE EXCEPTION 'PICKUP_HOURS_BASELINE_MISSING: %', k; END IF;
    IF v = fns->k->>1 THEN RAISE EXCEPTION 'PICKUP_HOURS_ALREADY_APPLIED: %', k; END IF;
    IF v <> fns->k->>0 THEN RAISE EXCEPTION 'PICKUP_HOURS_BASELINE_CHANGED: % %', k, v; END IF;
  END LOOP;
  CREATE TEMP TABLE geolock_fn_before ON COMMIT DROP AS
    SELECT p.oid::regprocedure::text AS fn, proowner, prosecdef, provolatile, proconfig::text AS cfg,
           coalesce(proacl::text,'default') AS acl
    FROM pg_proc p WHERE p.oid IN (SELECT to_regprocedure(x) FROM jsonb_object_keys(fns) x);
END $guard$;

DO $new_fns$
BEGIN
  IF to_regprocedure('routing_private.permitted_pickup_interval(jsonb,timestamp with time zone,timestamp with time zone,numeric)') IS NOT NULL
  OR to_regprocedure('routing_private.restrict_to_pickup_hours(jsonb,jsonb)') IS NOT NULL
  THEN RAISE EXCEPTION 'PICKUP_HOURS_ALREADY_APPLIED: helper functions exist'; END IF;
END $new_fns$;

CREATE OR REPLACE FUNCTION routing_private.permitted_pickup_interval(p jsonb, p_from timestamp with time zone, p_to timestamp with time zone, p_service numeric)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
 -- Earliest permitted interval (Asia/Kuala_Lumpur) that overlaps [p_from, p_to] for at
 -- least p_service minutes. DIRECT_DONATION: 09:00-18:00 every day. HUB_BATCH: the hub's
 -- operating_hours captured in the observation (a missing weekday = closed; '24:00' = end of
 -- day); invalid or missing hours give no interval. Returns NULL when nothing fits.
 SELECT jsonb_build_object('start',greatest(x.s,p_from),'end',least(x.e,p_to))
 FROM generate_series(((p_from AT TIME ZONE 'Asia/Kuala_Lumpur')::date-1)::timestamp,
                      ((p_to AT TIME ZONE 'Asia/Kuala_Lumpur')::date)::timestamp, interval '1 day') d
 CROSS JOIN LATERAL (
   SELECT '09:00'::text AS o, '18:00'::text AS c WHERE p->'listing'->>'source_type'='DIRECT_DONATION'
   UNION ALL
   SELECT iv->>'open', iv->>'close'
   FROM jsonb_array_elements(CASE WHEN p->'listing'->>'source_type'='HUB_BATCH'
                                   AND public.geolock_valid_operating_hours(p->'hub'->'operating_hours')
                                  THEN coalesce(p->'hub'->'operating_hours'->lower(to_char(d,'dy')),'[]'::jsonb)
                                  ELSE '[]'::jsonb END) iv
 ) h
 CROSS JOIN LATERAL (
   SELECT (d::date+h.o::time) AT TIME ZONE 'Asia/Kuala_Lumpur' AS s,
          CASE WHEN h.c='24:00' THEN (d::date+1)::timestamp AT TIME ZONE 'Asia/Kuala_Lumpur'
               ELSE (d::date+h.c::time) AT TIME ZONE 'Asia/Kuala_Lumpur' END AS e
 ) x
 WHERE least(x.e,p_to)>=greatest(x.s,p_from)+make_interval(secs=>(p_service*60)::double precision)
 ORDER BY x.s, x.e
 LIMIT 1
$function$;

CREATE OR REPLACE FUNCTION routing_private.restrict_to_pickup_hours(p jsonb, w jsonb)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
 -- Narrow window w to the earliest permitted pickup interval; an empty window (end = start)
 -- when none fits, so admission and every later check refuse the task.
 SELECT CASE WHEN iv IS NULL THEN w || jsonb_build_object('end', w->'start')
             ELSE w || jsonb_build_object('start', iv->'start', 'end', iv->'end') END
 FROM (SELECT routing_private.permitted_pickup_interval(p,(w->>'start')::timestamptz,
         (w->>'end')::timestamptz,(w->>'service')::numeric) AS iv) q
$function$;

REVOKE ALL ON FUNCTION routing_private.permitted_pickup_interval(jsonb,timestamp with time zone,timestamp with time zone,numeric) FROM PUBLIC;
REVOKE ALL ON FUNCTION routing_private.restrict_to_pickup_hours(jsonb,jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION routing_private.task_window(p jsonb, p_cut timestamp with time zone, p_policy jsonb)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
 SELECT CASE WHEN p_policy->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_1800'
  THEN routing_private.restrict_to_pickup_hours(p,w) ELSE w END
 FROM (SELECT jsonb_build_object('start',greatest(p_cut,(SELECT max((d->>'availability_start')::timestamptz) FROM jsonb_array_elements(p->'donations') d)),
 'end',least(p_cut+make_interval(secs=>((p_policy->>'horizon_minutes')::numeric*60)::double precision),
 (SELECT min((d->>'availability_end')::timestamptz) FROM jsonb_array_elements(p->'donations') d),
 (p->'listing'->>'listing_expires_at')::timestamptz),
 'service',CASE WHEN p->'listing'->>'source_type'='DIRECT_DONATION' THEN (p_policy->>'direct_service_minutes')::numeric ELSE (p_policy->>'hub_service_minutes')::numeric END) AS w) base
$function$;

CREATE OR REPLACE FUNCTION routing_private.observe_task(p_task uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
 SECURITY DEFINER
AS $function$
 SELECT jsonb_build_object('task',to_jsonb(t),'claim',to_jsonb(c),'lease',to_jsonb(le),'listing',to_jsonb(l),
 'has_route_assignment',EXISTS(SELECT 1 FROM public.active_task_route_assignments a WHERE a.task_id=t.task_id),
 'donations',(SELECT coalesce(jsonb_agg(jsonb_build_object('donation_id',d.donation_id,'donation_status',d.donation_status,
 'collection_path',d.collection_path,
 'pickup_road_node_id',d.pickup_road_node_id,'total_weight_kg',d.total_weight_kg,'availability_start',d.availability_start,
 'availability_end',d.availability_end,'updated_at',d.updated_at,'latitude',d.latitude,'longitude',d.longitude) ORDER BY d.donation_id),'[]') FROM public.donations d
 WHERE d.donation_id=l.donation_id OR d.donation_id IN(SELECT donation_id FROM public.hub_batch_members WHERE batch_id=l.batch_id AND membership_status='ACTIVE')),
 'batch',(SELECT to_jsonb(b) FROM public.hub_batches b WHERE b.batch_id=l.batch_id),
 'hub',(SELECT jsonb_build_object('hub_id',h.hub_id,'road_node_id',h.road_node_id,'latitude',h.latitude,'longitude',h.longitude,'active_flag',h.active_flag,'operating_hours',h.operating_hours)
 FROM public.community_hubs h JOIN public.hub_batches b ON b.hub_id=h.hub_id WHERE b.batch_id=l.batch_id),
 'inventory',(SELECT coalesce(jsonb_agg(to_jsonb(h) ORDER BY h.donation_id),'[]') FROM public.hub_inventory h WHERE h.donation_id IN
 (SELECT donation_id FROM public.hub_batch_members WHERE batch_id=l.batch_id AND membership_status='ACTIVE')))
 FROM public.pickup_tasks t JOIN public.donation_claims c ON c.claim_id=t.claim_id
 JOIN public.claim_leases le ON le.claim_id=c.claim_id JOIN public.listings l ON l.listing_id=t.listing_id
 WHERE t.task_id=p_task
$function$;

CREATE OR REPLACE FUNCTION routing_private.task_digest(p jsonb)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$ SELECT routing_private.hash(((p#-'{task,task_status}')-'has_route_assignment')#-'{hub,operating_hours}') $function$;

DO $verify$
BEGIN
  IF (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc WHERE oid='routing_private.task_window(jsonb,timestamp with time zone,jsonb)'::regprocedure) <> '3caefd2ac7388808a3f02cd43c0d3f8a'
  OR (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc WHERE oid='routing_private.observe_task(uuid)'::regprocedure) <> '78d757fadbf50b20823117ca862e89ad'
  OR (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc WHERE oid='routing_private.task_digest(jsonb)'::regprocedure) <> '16a0b0534c403a4f68b9bbda300ea1c1'
  THEN RAISE EXCEPTION 'PICKUP_HOURS_BODY_NOT_AS_REVIEWED'; END IF;
  IF EXISTS (SELECT p.oid::regprocedure::text, proowner, prosecdef, provolatile, proconfig::text, coalesce(proacl::text,'default')
             FROM pg_proc p WHERE p.oid IN ('routing_private.task_window(jsonb,timestamp with time zone,jsonb)'::regprocedure,'routing_private.observe_task(uuid)'::regprocedure,'routing_private.task_digest(jsonb)'::regprocedure)
             EXCEPT SELECT fn, proowner, prosecdef, provolatile, cfg, acl FROM geolock_fn_before)
  THEN RAISE EXCEPTION 'PICKUP_HOURS_OWNER_SECURITY_OR_GRANTS_CHANGED'; END IF;
END $verify$;

INSERT INTO routing_private.policies (request_id, body, digest)
SELECT '7a1c2e90-3b4d-4f5e-8a6b-2c9d0e1f2a3b', b, routing_private.hash(b)
FROM (SELECT body || jsonb_build_object('policy_version','geolock.routing-policy.v3-pickup-hours',
                                        'pickup_time_rule','HUB_OPERATING_HOURS_DIRECT_0900_1800') AS b
      FROM routing_private.policies WHERE policy_id='e2b7532f-e3b9-4107-948e-f20f08355b04') v;

COMMIT;
