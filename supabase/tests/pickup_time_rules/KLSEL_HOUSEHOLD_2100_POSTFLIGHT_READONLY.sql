-- NEW KLSEL only. Copy the cohort_cutoff_utc value from the preflight into
-- the SET LOCAL line, then run this whole script and compare counts/hashes.
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '30s';
SET LOCAL lock_timeout = '3s';
SET LOCAL TIME ZONE 'UTC';
-- SET LOCAL geolock.v4_cohort_cutoff = '<cohort_cutoff_utc from preflight>';

WITH functions(signature,expected_md5) AS (VALUES
 ('routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric,time)','82c1e557308a2b3a0eb9c735cce9d650'),
 ('routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric)','bea87ba7d29bcc57a514c93e1db04c45'),
 ('routing_private.task_window(jsonb,timestamptz,jsonb)','5cfda0f288f1445511951c1c69e3531e'),
 ('public.get_my_routing_overview()','11ffac8115cdbd4a579b575d4a74b1e6'),
 ('public.begin_my_routing_snapshot(uuid,uuid,uuid[])','0a52d0f20237a7e0ab41bf813a436b60')
)
SELECT signature, expected_md5, md5(replace(p.prosrc,chr(13),'')) AS actual_md5,
       md5(replace(p.prosrc,chr(13),'')) IS NOT DISTINCT FROM expected_md5 AS ok
FROM functions LEFT JOIN pg_proc p ON p.oid=to_regprocedure(signature)
ORDER BY signature;

WITH active AS (
 SELECT * FROM routing_private.policies ORDER BY created_at DESC,policy_id DESC LIMIT 1
), v3 AS (
 SELECT body,digest FROM routing_private.policies
 WHERE body->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_1800'
 ORDER BY created_at DESC,policy_id DESC LIMIT 1
), obs AS (
 SELECT '{"listing":{"source_type":"DIRECT_DONATION"},"donations":[]}'::jsonb AS household,
        '{"listing":{"source_type":"HUB_BATCH"},"donations":[],"hub":{"operating_hours":{"tue":[{"open":"22:00","close":"24:00"}]}}}'::jsonb AS hub
)
SELECT check_name, coalesce(ok,false) AS ok FROM active CROSS JOIN obs CROSS JOIN LATERAL (VALUES
 ('transaction is read only',current_setting('transaction_read_only')='on'),
 ('same cohort cutoff supplied',nullif(current_setting('geolock.v4_cohort_cutoff',true),'') IS NOT NULL),
 ('active policy is this migration''s v4 row with a valid digest',
  active.request_id='4522725d-8a45-4422-87c1-0ae90cdcdd49'
  AND active.body->>'policy_version'='geolock.routing-policy.v4-household-2100'
  AND active.body->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_2100'
  AND active.digest=routing_private.hash(active.body)),
 ('v3 remains valid and only the two policy version fields differ',
  (SELECT digest=routing_private.hash(body) AND active.body-'policy_version'-'pickup_time_rule'=body-'policy_version'-'pickup_time_rule' FROM v3)),
 ('claim lease and radius remain 360 min and 20 km',
  (SELECT claim_lease_minutes=360 AND geofence_radius_m=20000 FROM public.coordination_config WHERE singleton)),
 ('private overload is inaccessible to application roles',
  NOT EXISTS (
    SELECT 1 FROM pg_roles
    WHERE rolname IN ('anon','authenticated','service_role')
      AND has_function_privilege(oid,'routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric,time)','EXECUTE'))),
 ('v4 household 20:50 start finishes exactly at 21:00',
  (routing_private.task_window(household,'2026-12-01 20:50+08',active.body)->>'end')::timestamptz='2026-12-01 21:00+08'),
 ('v4 household 20:50 plus one microsecond is outside the service window',
  (routing_private.task_window(household,'2026-12-01 20:50:00.000001+08',active.body)->>'end')::timestamptz='2026-12-01 20:50:00.000001+08'),
 ('v3 household still closes at 18:00',
  (SELECT (routing_private.task_window(household,'2026-12-01 17:50+08',body)->>'end')::timestamptz='2026-12-01 18:00+08' FROM v3)),
 ('registered hub can finish at midnight, independent of the household cutoff',
  (routing_private.task_window(hub,'2026-12-01 23:45+08',active.body)->>'end')::timestamptz='2026-12-02 00:00+08')
) AS checks(check_name,ok);

SELECT policy_id,body->>'pickup_time_rule' AS pickup_time_rule,digest AS policy_digest
FROM routing_private.policies ORDER BY created_at DESC,policy_id DESC LIMIT 1;

-- Compare both fingerprints and counts before and after, using the same cutoff.
-- Only immutable IDs and digests are included, never route/claim status or personal data.
WITH cutoff AS (
  SELECT coalesce(nullif(current_setting('geolock.v4_cohort_cutoff',true),'')::timestamptz,
                  transaction_timestamp()) AS at
), v3_snapshots AS (
  SELECT s.snapshot_id,s.policy_id,s.digest,p.digest AS policy_digest
  FROM routing_private.snapshots s
  JOIN routing_private.policies p USING (policy_id)
  CROSS JOIN cutoff
  WHERE s.cutoff <= cutoff.at
    AND p.body->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_1800'
), v3_routes AS (
  SELECT b.route_id,c.candidate_id,c.digest,s.snapshot_id
  FROM routing_private.bindings b
  JOIN routing_private.candidates c USING (candidate_id)
  JOIN v3_snapshots s USING (snapshot_id)
  CROSS JOIN cutoff
  WHERE b.created_at <= cutoff.at
)
SELECT cutoff.at AS cohort_cutoff_utc,
       (SELECT count(*) FROM v3_snapshots) AS v3_snapshots,
       (SELECT md5(coalesce(string_agg(concat_ws(':',snapshot_id,policy_id,digest,policy_digest),
                                     E'\n' ORDER BY snapshot_id),'')) FROM v3_snapshots) AS snapshot_fingerprint,
       (SELECT count(*) FROM v3_routes) AS v3_routes,
       (SELECT md5(coalesce(string_agg(concat_ws(':',route_id,candidate_id,digest,snapshot_id),
                                     E'\n' ORDER BY route_id),'')) FROM v3_routes) AS route_fingerprint
FROM cutoff;
COMMIT;
