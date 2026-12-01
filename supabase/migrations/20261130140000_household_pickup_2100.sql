-- Activate a new pickup-hours policy for new snapshots and claims.
-- Sealed snapshots and route checks continue to use their captured policy.
BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $guard$
BEGIN
  IF EXISTS (SELECT 1 FROM routing_private.policies
              WHERE body->>'pickup_time_rule' = 'HUB_OPERATING_HOURS_DIRECT_0900_2100')
  THEN RAISE EXCEPTION 'HOUSEHOLD_2100_ALREADY_APPLIED'; END IF;

  IF to_regprocedure('routing_private.claim_pickup_window(uuid,timestamptz)') IS NULL
  OR (SELECT body->>'pickup_time_rule' FROM routing_private.policies
      ORDER BY created_at DESC, policy_id DESC LIMIT 1)
     IS DISTINCT FROM 'HUB_OPERATING_HOURS_DIRECT_0900_1800'
  OR (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc
      WHERE oid = to_regprocedure('routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric)'))
     IS DISTINCT FROM '86afa79a0168b3bfda18fe01121ff410'
  OR (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc
      WHERE oid = to_regprocedure('routing_private.task_window(jsonb,timestamptz,jsonb)'))
     IS DISTINCT FROM '3caefd2ac7388808a3f02cd43c0d3f8a'
  OR (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc
      WHERE oid = to_regprocedure('public.get_my_routing_overview()'))
     IS DISTINCT FROM 'aae6de57397515712518dcdc6c72b762'
  THEN RAISE EXCEPTION 'HOUSEHOLD_2100_UNEXPECTED_BASE'; END IF;
END $guard$;

CREATE FUNCTION routing_private.permitted_pickup_interval(p jsonb, p_from timestamp with time zone, p_to timestamp with time zone, p_service numeric, p_household_close time without time zone) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
 -- Earliest permitted interval (Asia/Kuala_Lumpur) that overlaps [p_from, p_to] for at
 -- least p_service minutes. DIRECT_DONATION: 09:00 to the policy cutoff. HUB_BATCH: the hub's
 -- operating_hours captured in the observation (a missing weekday = closed; '24:00' = end of
 -- day); invalid or missing hours give no interval. Returns NULL when nothing fits.
 SELECT jsonb_build_object('start',greatest(x.s,p_from),'end',least(x.e,p_to))
 FROM generate_series(((p_from AT TIME ZONE 'Asia/Kuala_Lumpur')::date-1)::timestamp,
                      ((p_to AT TIME ZONE 'Asia/Kuala_Lumpur')::date)::timestamp, interval '1 day') d
 CROSS JOIN LATERAL (
   SELECT '09:00'::text AS o, p_household_close::text AS c WHERE p->'listing'->>'source_type'='DIRECT_DONATION'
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
$$;

REVOKE ALL ON FUNCTION routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric,time) FROM PUBLIC, anon, authenticated, service_role;

-- Keep the original entry point for v3, including the original 18:00 cutoff.
CREATE OR REPLACE FUNCTION routing_private.permitted_pickup_interval(p jsonb, p_from timestamp with time zone, p_to timestamp with time zone, p_service numeric) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
 SELECT routing_private.permitted_pickup_interval(p, p_from, p_to, p_service, time '18:00')
$$;

CREATE OR REPLACE FUNCTION routing_private.task_window(p jsonb, p_cut timestamp with time zone, p_policy jsonb) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
 SELECT CASE p_policy->>'pickup_time_rule'
  WHEN 'HUB_OPERATING_HOURS_DIRECT_0900_1800' THEN routing_private.restrict_to_pickup_hours(p,w)
  WHEN 'HUB_OPERATING_HOURS_DIRECT_0900_2100' THEN
   CASE WHEN iv IS NULL THEN w || jsonb_build_object('end',w->'start')
        ELSE w || iv END
  ELSE w END
 FROM (SELECT jsonb_build_object('start',greatest(p_cut,(SELECT max((d->>'availability_start')::timestamptz) FROM jsonb_array_elements(p->'donations') d)),
 'end',least(p_cut+make_interval(secs=>((p_policy->>'horizon_minutes')::numeric*60)::double precision),
 (SELECT min((d->>'availability_end')::timestamptz) FROM jsonb_array_elements(p->'donations') d),
 (p->'listing'->>'listing_expires_at')::timestamptz),
 'service',CASE WHEN p->'listing'->>'source_type'='DIRECT_DONATION' THEN (p_policy->>'direct_service_minutes')::numeric ELSE (p_policy->>'hub_service_minutes')::numeric END) AS w) base
 LEFT JOIN LATERAL (
  SELECT routing_private.permitted_pickup_interval(p,(w->>'start')::timestamptz,
   (w->>'end')::timestamptz,(w->>'service')::numeric,time '21:00') AS iv
  WHERE p_policy->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_2100'
 ) hours ON true
$$;

-- An additive display field. Existing clients can keep using the policy ID.
CREATE OR REPLACE FUNCTION public.get_my_routing_overview() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE ngo uuid:=auth.uid(); pol routing_private.policies%rowtype; cut timestamptz:=statement_timestamp(); BEGIN
 IF ngo IS NULL OR NOT EXISTS(SELECT 1 FROM public.ngo_profiles n JOIN public.user_profiles u ON u.user_id=n.user_id AND u.role=n.role WHERE n.user_id=ngo AND n.role='NGO') THEN RAISE EXCEPTION 'NGO_PROFILE_REQUIRED'; END IF;
 SELECT * INTO pol FROM routing_private.policies ORDER BY created_at DESC,policy_id LIMIT 1;
 RETURN jsonb_build_object('contract','geolock.ngo-routing.v1','ngo_id',ngo,'server_now',cut,'policy_id',pol.policy_id,
 'pickup_time_rule',pol.body->>'pickup_time_rule',
 'authorization_enforced',EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.pickup_tasks'::regclass AND tgname='routing_task_authority' AND tgenabled='O'),
 'eligible_tasks',(SELECT coalesce(jsonb_agg(jsonb_build_object('task_id',t.task_id,'claim_id',t.claim_id,'load_kg',t.load_kg,
 'pickup_road_node_id',t.pickup_road_node_id,'task_status',t.task_status,'source_type',l.source_type,'title',d.title) ORDER BY t.created_at,t.task_id),'[]')
 FROM public.pickup_tasks t JOIN public.listings l USING(listing_id) LEFT JOIN public.donations d ON d.donation_id=l.donation_id
 WHERE t.ngo_user_id=ngo AND pol.policy_id IS NOT NULL AND routing_private.admissible(routing_private.observe_task(t.task_id),ngo,cut,pol.body)),
 'routes',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.created_at DESC),'[]') FROM
 (SELECT r.route_id,r.route_status,r.vehicle_id,r.total_distance_km,r.total_duration_min,b.created_at FROM routing_private.bindings b
 JOIN public.pickup_routes r USING(route_id) WHERE b.ngo_id=ngo AND r.ngo_user_id=ngo ORDER BY b.created_at DESC LIMIT 30) x));
END $$;

INSERT INTO routing_private.policies (request_id, body, digest)
SELECT '4522725d-8a45-4422-87c1-0ae90cdcdd49', revised, routing_private.hash(revised)
FROM (
  SELECT body || jsonb_build_object(
    'policy_version','geolock.routing-policy.v4-household-2100',
    'pickup_time_rule','HUB_OPERATING_HOURS_DIRECT_0900_2100') AS revised
  FROM routing_private.policies
  ORDER BY created_at DESC, policy_id DESC LIMIT 1
) active;

COMMIT;
