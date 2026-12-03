-- Phase 3 pre-deployment checklist for NEW KLSEL (ppwmdsyoesvhgmqiaoxa) ONLY.
-- READ ONLY: one READ ONLY transaction; SELECTs over catalogues and aggregate
-- counts; only STABLE/read functions are called; no personal data; ends in
-- ROLLBACK. Every check row must show ok = true before 20261203100000 may be
-- proposed for deployment. A check whose object is missing reports ok = false
-- (it never disappears). Never run against OLD DEV.
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '15s';

WITH k(name, sig) AS (VALUES
    ('inner',    'public.authorize_my_routing_candidate(uuid,uuid,timestamptz)'),
    ('wrapper',  'public.authorize_and_start_my_route(uuid,uuid)'),
    ('actor',    'routing_private.actor_lock(uuid,boolean)'),
    ('recovery', 'public.get_my_historical_planning_recovery(uuid,uuid)'),
    ('fence',    'routing_private.fence_expired_routing_candidate()'),
    ('horizon',  'routing_private.planning_horizon_end(timestamptz,jsonb)'),
    ('attest',   'public.attest_routing_candidate(uuid,text,jsonb)')
), f AS (
    -- to_regprocedure returns NULL (not an error) for a missing function, so
    -- every named check below still produces exactly one row, with ok = false.
    SELECT k.name, k.sig, p.oid, p.prosrc, p.prosecdef, pg_get_userbyid(p.proowner)::text AS owner
    FROM k LEFT JOIN pg_proc p ON p.oid = to_regprocedure(k.sig)
), src AS (
    SELECT name, sig, oid, coalesce(prosrc, '') AS prosrc, prosecdef, owner FROM f
), writers AS (
    SELECT p.oid,
           p.prosrc ~* 'insert\s+into\s+(public\.)?pickup_routes\M'
             OR p.prosrc ~* 'insert\s+into\s+routing_private\.bindings\M' AS writes_routes,
           p.prosrc ~* 'insert\s+into\s+routing_private\.validations\M' AS writes_validations
    FROM pg_proc p
)
SELECT check_id, coalesce(ok, false) AS ok, detail FROM (
  -- A. Premises of the safety proof inside the deployed functions.
  SELECT 'A1 inner auth takes the NGO advisory lock' AS check_id,
         position('PERFORM routing_private.actor_lock(ngo);' IN prosrc) > 0 AS ok, sig AS detail
  FROM src WHERE name = 'inner'
  UNION ALL
  SELECT 'A2 inner auth requires a digest-matched validation',
         position('FROM routing_private.validations WHERE candidate_id=c.candidate_id AND candidate_digest=c.digest' IN prosrc) > 0, sig
  FROM src WHERE name = 'inner'
  UNION ALL
  SELECT 'A3 inner auth bounds departure by cutoff + horizon_minutes',
         position('cutoff_end:=s.cutoff+make_interval(secs=>((policy->>''horizon_minutes'')::numeric*60)::double precision);' IN prosrc) > 0
         AND position('p_depart_at>cutoff_end) THEN RAISE EXCEPTION ''INVALID_DEPARTURE''' IN prosrc) > 0
         AND position('p_depart_at:=clock_timestamp();' IN prosrc) > 0, sig
  FROM src WHERE name = 'inner'
  UNION ALL
  SELECT 'A4 Start Route wrapper locks and calls inner auth with AUTO_NOW',
         position('PERFORM routing_private.actor_lock(ngo);' IN prosrc) > 0
         AND position('public.authorize_my_routing_candidate(inner_request, p_candidate, NULL)' IN prosrc) > 0, sig
  FROM src WHERE name = 'wrapper'
  UNION ALL
  SELECT 'A5 actor_lock key equals the recovery NGO lock key',
         position('hashtextextended(''routing-ngo:''||p_ngo::text,0)' IN prosrc) > 0, sig
  FROM src WHERE name = 'actor'
  UNION ALL
  SELECT 'A6 fence trigger function and helper are the 20261201 versions',
         (SELECT position('SEALED_SNAPSHOT_REQUIRED' IN prosrc) > 0 AND position('SNAPSHOT_EXPIRED' IN prosrc) > 0
          FROM src WHERE name = 'fence')
         AND (SELECT position('minutes <= 1440' IN prosrc) > 0 FROM src WHERE name = 'horizon'),
         'fence + planning_horizon_end'
  UNION ALL
  SELECT 'A7 deployed recovery function is still the 20261201 version (pre-Phase 3)',
         position('s.sealed_at IS NULL' IN prosrc) > 0 AND position('EXPIRED_UNATTESTED' IN prosrc) = 0, sig
  FROM src WHERE name = 'recovery'
  -- B. Only the inner authorisation writes routes/bindings; only attestation writes validations.
  UNION ALL
  SELECT 'B1 sole writer of public.pickup_routes / routing_private.bindings',
         (SELECT coalesce(array_agg(w.oid ORDER BY w.oid), '{}') FROM writers w WHERE w.writes_routes)
           = (SELECT array_agg(oid) FROM src WHERE name = 'inner' AND oid IS NOT NULL),
         (SELECT coalesce(string_agg(w.oid::regprocedure::text, ', ' ORDER BY w.oid), 'none') FROM writers w WHERE w.writes_routes)
  UNION ALL
  SELECT 'B2 sole writer of routing_private.validations',
         (SELECT coalesce(array_agg(w.oid ORDER BY w.oid), '{}') FROM writers w WHERE w.writes_validations)
           = (SELECT array_agg(oid) FROM src WHERE name = 'attest' AND oid IS NOT NULL),
         (SELECT coalesce(string_agg(w.oid::regprocedure::text, ', ' ORDER BY w.oid), 'none') FROM writers w WHERE w.writes_validations)
  -- C. Privileges.
  UNION ALL
  SELECT 'C1 clients cannot execute inner authorisation',
         oid IS NOT NULL
         AND NOT has_function_privilege('authenticated', oid, 'EXECUTE')
         AND NOT has_function_privilege('anon', oid, 'EXECUTE'), sig
  FROM src WHERE name = 'inner'
  UNION ALL
  SELECT 'C2 clients cannot write routes, bindings, candidates, validations or snapshots',
         NOT has_table_privilege('authenticated', 'public.pickup_routes', 'INSERT,UPDATE,DELETE')
         AND NOT has_table_privilege('anon', 'public.pickup_routes', 'INSERT,UPDATE,DELETE')
         AND NOT has_table_privilege('authenticated', 'routing_private.bindings', 'INSERT,UPDATE,DELETE')
         AND NOT has_table_privilege('authenticated', 'routing_private.candidates', 'INSERT,UPDATE,DELETE')
         AND NOT has_table_privilege('authenticated', 'routing_private.validations', 'INSERT,UPDATE,DELETE')
         AND NOT has_table_privilege('authenticated', 'routing_private.snapshots', 'INSERT,UPDATE,DELETE'), NULL
  UNION ALL
  SELECT 'C3 recovery RPC: authenticated only, SECURITY DEFINER',
         oid IS NOT NULL
         AND has_function_privilege('authenticated', oid, 'EXECUTE') AND NOT has_function_privilege('anon', oid, 'EXECUTE')
         AND prosecdef, 'owner=' || coalesce(owner, 'missing')
  FROM src WHERE name = 'recovery'
  -- D. Triggers (tgenabled is "char": cast before concatenating).
  UNION ALL
  SELECT 'D1 candidate fence is ENABLE ALWAYS',
         (SELECT bool_and(t.tgenabled = 'A') FROM pg_trigger t
          WHERE t.tgrelid = 'routing_private.candidates'::regclass AND t.tgname = 'fence_expired_routing_candidate'),
         (SELECT string_agg(t.tgname || '=' || t.tgenabled::text, ', ') FROM pg_trigger t
          WHERE t.tgrelid = 'routing_private.candidates'::regclass AND t.tgname = 'fence_expired_routing_candidate')
  UNION ALL
  SELECT 'D2 snapshot cutoff/body immutability guard enabled',
         (SELECT bool_and(t.tgenabled IN ('O', 'A')) FROM pg_trigger t
          WHERE t.tgrelid = 'routing_private.snapshots'::regclass AND t.tgname = 'snapshot_seal_guard'),
         (SELECT string_agg(t.tgname || '=' || t.tgenabled::text, ', ') FROM pg_trigger t
          WHERE t.tgrelid = 'routing_private.snapshots'::regclass AND t.tgname = 'snapshot_seal_guard')
  -- E. Data the proof depends on (aggregates only).
  UNION ALL
  SELECT 'E1 every policy horizon is in (0, 1440] minutes',
         count(*) > 0 AND bool_and(CASE WHEN body->>'horizon_minutes' ~ '^[0-9]+(\.[0-9]+)?$'
                                       THEN (body->>'horizon_minutes')::numeric > 0
                                            AND (body->>'horizon_minutes')::numeric <= 1440
                                       ELSE false END),
         count(*)::text || ' policies'
  FROM routing_private.policies
  UNION ALL
  SELECT 'E2 default isolation is read committed', current_setting('default_transaction_isolation') = 'read committed', NULL
) checks
ORDER BY check_id;

-- F. Impact preview (aggregates only; informational, no ok column).
WITH s AS (
    SELECT s.snapshot_id, s.ngo_id, s.matrix_id, s.sealed_at,
           routing_private.planning_horizon_end(s.cutoff, s.body) AS horizon_end
    FROM routing_private.snapshots s
), e AS (
    SELECT s.*,
           (SELECT count(*) FROM routing_private.candidates c WHERE c.snapshot_id = s.snapshot_id) AS candidates,
           EXISTS (SELECT FROM routing_private.validations v JOIN routing_private.candidates c USING (candidate_id)
                   WHERE c.snapshot_id = s.snapshot_id) AS any_validation,
           EXISTS (SELECT FROM routing_private.bindings b JOIN routing_private.candidates c USING (candidate_id)
                   WHERE c.snapshot_id = s.snapshot_id)
           OR EXISTS (SELECT FROM public.pickup_routes r WHERE r.ngo_user_id = s.ngo_id AND r.matrix_id = s.matrix_id::text) AS routed
    FROM s
)
SELECT 'F1 expired, unsealed, no candidate, no route (P3-1 candidates)' AS preview,
       count(*) FILTER (WHERE horizon_end < clock_timestamp() AND sealed_at IS NULL AND candidates = 0 AND NOT routed) AS snapshots
FROM e
UNION ALL
SELECT 'F2 expired, candidates, no validation, no route (P3-2 candidates)',
       count(*) FILTER (WHERE horizon_end < clock_timestamp() AND candidates > 0 AND NOT any_validation AND NOT routed)
FROM e
UNION ALL
SELECT 'F3 snapshots with NULL horizon (stay UNCONFIRMED)', count(*) FILTER (WHERE horizon_end IS NULL) FROM e;

ROLLBACK;
