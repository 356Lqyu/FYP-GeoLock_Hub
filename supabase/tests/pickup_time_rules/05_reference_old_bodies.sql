-- Reference copies of the deployed (pre-migration) bodies, for comparison only.
DROP SCHEMA IF EXISTS pt_old CASCADE; CREATE SCHEMA pt_old;
CREATE FUNCTION pt_old.task_window(p jsonb, p_cut timestamptz, p_policy jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE
 SET search_path TO 'pg_catalog','pg_temp' SET "TimeZone" TO 'UTC' SET extra_float_digits TO '0' AS $f$
 SELECT jsonb_build_object('start',greatest(p_cut,(SELECT max((d->>'availability_start')::timestamptz) FROM jsonb_array_elements(p->'donations') d)),
 'end',least(p_cut+make_interval(secs=>((p_policy->>'horizon_minutes')::numeric*60)::double precision),
 (SELECT min((d->>'availability_end')::timestamptz) FROM jsonb_array_elements(p->'donations') d),
 (p->'listing'->>'listing_expires_at')::timestamptz),
 'service',CASE WHEN p->'listing'->>'source_type'='DIRECT_DONATION' THEN (p_policy->>'direct_service_minutes')::numeric ELSE (p_policy->>'hub_service_minutes')::numeric END)
$f$;
CREATE FUNCTION pt_old.task_digest(p jsonb) RETURNS text LANGUAGE sql IMMUTABLE
 SET search_path TO 'pg_catalog','pg_temp' SET "TimeZone" TO 'UTC' SET extra_float_digits TO '0' AS $f$ SELECT routing_private.hash((p#-'{task,task_status}')-'has_route_assignment') $f$;
