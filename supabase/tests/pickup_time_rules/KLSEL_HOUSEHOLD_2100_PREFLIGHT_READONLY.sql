-- NEW KLSEL (ppwmdsyoesvhgmqiaoxa) only. Verify the project in the dashboard
-- before running. SQL has no portable project-ref check.
-- All ok values must be true. Save the policy ID/digest and the cohort results.
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '30s';
SET LOCAL lock_timeout = '3s';
SET LOCAL TIME ZONE 'UTC';

WITH functions(signature,expected_md5) AS (VALUES
 ('routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric)','86afa79a0168b3bfda18fe01121ff410'),
 ('routing_private.task_window(jsonb,timestamptz,jsonb)','3caefd2ac7388808a3f02cd43c0d3f8a'),
 ('public.get_my_routing_overview()','aae6de57397515712518dcdc6c72b762'),
 ('public.begin_my_routing_snapshot(uuid,uuid,uuid[])','0a52d0f20237a7e0ab41bf813a436b60')
)
SELECT signature, expected_md5, md5(replace(p.prosrc,chr(13),'')) AS actual_md5,
       md5(replace(p.prosrc,chr(13),'')) IS NOT DISTINCT FROM expected_md5 AS ok
FROM functions LEFT JOIN pg_proc p ON p.oid=to_regprocedure(signature)
ORDER BY signature;

WITH active AS (
 SELECT * FROM routing_private.policies ORDER BY created_at DESC,policy_id DESC LIMIT 1
), policy_table AS (
 SELECT * FROM pg_class WHERE oid=to_regclass('routing_private.policies')
), required_columns(name,type_name,needs_default) AS (VALUES
 ('policy_id','uuid',true),('request_id','uuid',false),('body','jsonb',false),
 ('digest','text',false),('created_at','timestamp with time zone',true)
), replacements(signature) AS (VALUES
 ('routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric)'),
 ('routing_private.task_window(jsonb,timestamptz,jsonb)'),
 ('public.get_my_routing_overview()')
)
SELECT check_name, coalesce(ok,false) AS ok FROM (VALUES
 ('transaction is read only',current_setting('transaction_read_only')='on'),
 ('v3 is active and its body matches its digest',
  (SELECT body->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_1800'
       AND body->>'policy_version'='geolock.routing-policy.v3-pickup-hours'
       AND digest=routing_private.hash(body) FROM active)),
 ('v4 policy, request ID and helper overload are absent',
  NOT EXISTS (SELECT 1 FROM routing_private.policies
              WHERE body->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_2100'
                 OR body->>'policy_version'='geolock.routing-policy.v4-household-2100'
                 OR request_id='4522725d-8a45-4422-87c1-0ae90cdcdd49')
  AND to_regprocedure('routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric,time)') IS NULL),
 ('claim window, v3 restriction and hub hours helpers exist',
  to_regprocedure('routing_private.claim_pickup_window(uuid,timestamptz)') IS NOT NULL
  AND to_regprocedure('routing_private.restrict_to_pickup_hours(jsonb,jsonb)') IS NOT NULL
  AND to_regprocedure('public.geolock_valid_operating_hours(jsonb)') IS NOT NULL),
 ('policy and claim constants match the reviewed baseline',
  (SELECT body->>'direct_service_minutes'='10' AND body->>'hub_service_minutes'='15'
          AND body->>'dispatch_margin_minutes'='15' AND body->>'horizon_minutes'='240'
   FROM active)
  AND (SELECT claim_lease_minutes=360 AND geofence_radius_m=20000
       FROM public.coordination_config WHERE singleton)),
 ('required roles exist', (SELECT count(*) FROM pg_roles WHERE rolname IN ('anon','authenticated','service_role'))=3),
 ('migration operator has schema, function and policy privileges',
  has_schema_privilege(current_user,to_regnamespace('public'),'USAGE')
  AND has_schema_privilege(current_user,to_regnamespace('routing_private'),'USAGE')
  AND has_schema_privilege(current_user,to_regnamespace('routing_private'),'CREATE')
  AND has_table_privilege(current_user,to_regclass('routing_private.policies'),'SELECT')
  AND has_table_privilege(current_user,to_regclass('routing_private.policies'),'INSERT')
  AND (SELECT rolbypassrls OR rolsuper OR
            (pg_has_role(relowner,'USAGE') AND NOT relforcerowsecurity)
       FROM policy_table CROSS JOIN pg_roles WHERE rolname=current_user)
  AND NOT EXISTS (
   SELECT 1 FROM replacements LEFT JOIN pg_proc p ON p.oid=to_regprocedure(signature)
   WHERE p.oid IS NULL OR NOT pg_has_role(p.proowner,'USAGE'))),
 ('policy table has RLS, required columns, defaults, primary key and unique request ID',
  (SELECT relrowsecurity AND relkind='r' FROM policy_table)
  AND NOT EXISTS (
   SELECT 1 FROM required_columns c
   LEFT JOIN pg_attribute a ON a.attrelid=to_regclass('routing_private.policies')
       AND a.attname=c.name AND NOT a.attisdropped
   WHERE a.attnum IS NULL OR format_type(a.atttypid,a.atttypmod)<>c.type_name OR NOT a.attnotnull
      OR (c.needs_default AND NOT a.atthasdef))
  AND (SELECT count(*) FROM pg_constraint
       WHERE conrelid=to_regclass('routing_private.policies') AND convalidated
         AND (contype='p' AND pg_get_constraintdef(oid)='PRIMARY KEY (policy_id)'
           OR contype='u' AND pg_get_constraintdef(oid)='UNIQUE (request_id)'))=2),
 ('role grants preserve the public RPC and keep policy writes private',
  has_function_privilege(to_regrole('authenticated'),to_regprocedure('public.get_my_routing_overview()'),'EXECUTE')
  AND NOT has_function_privilege(to_regrole('anon'),to_regprocedure('public.get_my_routing_overview()'),'EXECUTE')
  AND NOT has_table_privilege(to_regrole('authenticated'),to_regclass('routing_private.policies'),'INSERT,UPDATE,DELETE')
  AND NOT has_table_privilege(to_regrole('anon'),to_regclass('routing_private.policies'),'INSERT,UPDATE,DELETE')
  AND NOT has_function_privilege(to_regrole('authenticated'),
         to_regprocedure('routing_private.claim_pickup_window(uuid,timestamptz)'),'EXECUTE')),
 ('snapshots and route bindings retain their validated foreign-key chain',
  (SELECT count(*) FROM pg_constraint WHERE convalidated AND contype='f' AND (
    (conrelid=to_regclass('routing_private.snapshots') AND confrelid=to_regclass('routing_private.policies')
     AND conname='snapshots_policy_id_fkey')
    OR (conrelid=to_regclass('routing_private.candidates') AND confrelid=to_regclass('routing_private.snapshots')
     AND conname='candidates_snapshot_id_fkey')
    OR (conrelid=to_regclass('routing_private.bindings') AND confrelid=to_regclass('routing_private.candidates')
     AND conname='bindings_candidate_id_fkey')))=3),
 ('every v3 snapshot still carries its referenced policy body',
  NOT EXISTS (
   SELECT 1 FROM routing_private.snapshots s JOIN routing_private.policies p USING (policy_id)
   WHERE p.body->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_1800'
     AND s.body->'policy' IS DISTINCT FROM p.body))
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
