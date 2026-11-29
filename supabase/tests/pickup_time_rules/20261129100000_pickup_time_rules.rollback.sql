-- ROLLBACK for 20261129100000_pickup_time_rules.sql. NOT a migration; run only if asked.
-- Restores the deployed bodies of task_window, observe_task and task_digest and drops the two
-- helpers. routing_private.policies is append-only, so policy v3 cannot be deleted: this script
-- appends a policy identical to v2 (policy_version ...v2-reinstated, no pickup_time_rule) so the
-- app is again given a v2-equivalent policy. Snapshots already taken under v3 lose the rule
-- once task_window is restored. Deletes nothing.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $guard$
DECLARE v text; k text; fns jsonb := '{"routing_private.task_window(jsonb,timestamp with time zone,jsonb)":["3caefd2ac7388808a3f02cd43c0d3f8a","82362da140f544be5d5ca5c622183fbb"],
 "routing_private.observe_task(uuid)":["78d757fadbf50b20823117ca862e89ad","53f058161125f26980f65303d45dccc1"],
 "routing_private.task_digest(jsonb)":["16a0b0534c403a4f68b9bbda300ea1c1","e28f2dba4773bbbe8e32a700047e6f6e"]}';
BEGIN
  FOR k IN SELECT jsonb_object_keys(fns) LOOP
    SELECT md5(replace(prosrc,chr(13),'')) INTO v FROM pg_proc WHERE oid = to_regprocedure(k);
    IF v IS NULL THEN RAISE EXCEPTION 'PICKUP_HOURS_ROLLBACK_BASELINE_MISSING: %', k; END IF;
    IF v = fns->k->>1 THEN RAISE EXCEPTION 'PICKUP_HOURS_ROLLBACK_ALREADY_APPLIED: %', k; END IF;
    IF v <> fns->k->>0 THEN RAISE EXCEPTION 'PICKUP_HOURS_ROLLBACK_BASELINE_CHANGED: % %', k, v; END IF;
  END LOOP;
  CREATE TEMP TABLE geolock_fn_before ON COMMIT DROP AS
    SELECT p.oid::regprocedure::text AS fn, proowner, prosecdef, provolatile, proconfig::text AS cfg,
           coalesce(proacl::text,'default') AS acl
    FROM pg_proc p WHERE p.oid IN (SELECT to_regprocedure(x) FROM jsonb_object_keys(fns) x);
END $guard$;

CREATE OR REPLACE FUNCTION routing_private.task_window(p jsonb, p_cut timestamp with time zone, p_policy jsonb)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
 SELECT jsonb_build_object('start',greatest(p_cut,(SELECT max((d->>'availability_start')::timestamptz) FROM jsonb_array_elements(p->'donations') d)),
 'end',least(p_cut+make_interval(secs=>((p_policy->>'horizon_minutes')::numeric*60)::double precision),
 (SELECT min((d->>'availability_end')::timestamptz) FROM jsonb_array_elements(p->'donations') d),
 (p->'listing'->>'listing_expires_at')::timestamptz),
 'service',CASE WHEN p->'listing'->>'source_type'='DIRECT_DONATION' THEN (p_policy->>'direct_service_minutes')::numeric ELSE (p_policy->>'hub_service_minutes')::numeric END)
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
 'hub',(SELECT jsonb_build_object('hub_id',h.hub_id,'road_node_id',h.road_node_id,'latitude',h.latitude,'longitude',h.longitude,'active_flag',h.active_flag)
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
AS $function$ SELECT routing_private.hash((p#-'{task,task_status}')-'has_route_assignment') $function$;

DROP FUNCTION routing_private.restrict_to_pickup_hours(jsonb,jsonb);
DROP FUNCTION routing_private.permitted_pickup_interval(jsonb,timestamp with time zone,timestamp with time zone,numeric);

DO $verify$
BEGIN
  IF (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc WHERE oid='routing_private.task_window(jsonb,timestamp with time zone,jsonb)'::regprocedure) <> '82362da140f544be5d5ca5c622183fbb'
  OR (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc WHERE oid='routing_private.observe_task(uuid)'::regprocedure) <> '53f058161125f26980f65303d45dccc1'
  OR (SELECT md5(replace(prosrc,chr(13),'')) FROM pg_proc WHERE oid='routing_private.task_digest(jsonb)'::regprocedure) <> 'e28f2dba4773bbbe8e32a700047e6f6e'
  THEN RAISE EXCEPTION 'PICKUP_HOURS_ROLLBACK_BODY_NOT_AS_REVIEWED'; END IF;
  IF EXISTS (SELECT p.oid::regprocedure::text, proowner, prosecdef, provolatile, proconfig::text, coalesce(proacl::text,'default')
             FROM pg_proc p WHERE p.oid IN ('routing_private.task_window(jsonb,timestamp with time zone,jsonb)'::regprocedure,'routing_private.observe_task(uuid)'::regprocedure,'routing_private.task_digest(jsonb)'::regprocedure)
             EXCEPT SELECT fn, proowner, prosecdef, provolatile, cfg, acl FROM geolock_fn_before)
  THEN RAISE EXCEPTION 'PICKUP_HOURS_ROLLBACK_OWNER_SECURITY_OR_GRANTS_CHANGED'; END IF;
END $verify$;

INSERT INTO routing_private.policies (request_id, body, digest)
SELECT '9d3b6f12-4c5e-4a7b-9c8d-1e2f3a4b5c6d', b, routing_private.hash(b)
FROM (SELECT body || jsonb_build_object('policy_version','geolock.routing-policy.v2-per-task-lease-reinstated') AS b
      FROM routing_private.policies WHERE policy_id='e2b7532f-e3b9-4107-948e-f20f08355b04') v;

COMMIT;
