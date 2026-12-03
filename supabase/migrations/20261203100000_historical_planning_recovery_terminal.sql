-- Phase 3: terminal historical planning outcomes for worker database outages.
-- LOCAL ONLY until explicitly approved. Do not apply to NEW KLSEL without the
-- read-only pre-deployment checklist (KLSEL_HISTORICAL_RECOVERY_TERMINAL_READONLY.sql).
--
-- Replaces ONLY public.get_my_historical_planning_recovery(uuid,uuid) from
-- 20261201100000_historical_planning_recovery.sql. The candidate fence trigger,
-- planning_horizon_end, the contract string, ownership/isolation/lock checks,
-- grants and every authorisation, start, claim, lease and custody function are
-- unchanged.
--   P3-1  An expired snapshot with no candidate, route or receipt is
--         EXPIRED_NO_COMMIT even if it was never sealed or has no matrix.
--   P3-2  New EXPIRED_UNATTESTED: candidates exist, none has ANY validation
--         row, no route or receipt, and checked_at > horizon_end.
-- Clients that do not know EXPIRED_UNATTESTED reject it and keep the request.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- Preflight guard: abort unless the deployed base is exactly the 20261201
-- recovery function (body md5 with CR removed) and the candidate fence is on.
DO $guard$
DECLARE body_md5 text;
BEGIN
 SELECT md5(replace(p.prosrc, E'\r', '')) INTO body_md5 FROM pg_proc p
 WHERE p.oid = to_regprocedure('public.get_my_historical_planning_recovery(uuid,uuid)');
 IF body_md5 IS DISTINCT FROM 'dc0fe3efb3bc143a2d0ab6e125fa2d54' THEN
  RAISE EXCEPTION 'PHASE3_BASE_MISMATCH: recovery body %', coalesce(body_md5, 'missing');
 END IF;
 IF NOT EXISTS (SELECT FROM pg_trigger t WHERE t.tgrelid = 'routing_private.candidates'::regclass
                AND t.tgname = 'fence_expired_routing_candidate' AND t.tgenabled = 'A') THEN
  RAISE EXCEPTION 'PHASE3_BASE_MISMATCH: candidate fence not ENABLE ALWAYS';
 END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public.get_my_historical_planning_recovery(p_request uuid, p_snapshot uuid)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path TO pg_catalog, pg_temp
SET "TimeZone" TO 'UTC'
AS $$
DECLARE
 ngo uuid := auth.uid();
 s routing_private.snapshots%rowtype;
 horizon_end timestamptz;
 checked_at timestamptz;
 automatic_request uuid;
 evidence record;
 evidence_body jsonb := '{}'::jsonb;
 status text;
BEGIN
 IF ngo IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
 IF NOT EXISTS (
  SELECT FROM public.ngo_profiles n JOIN public.user_profiles u ON u.user_id = n.user_id AND u.role = n.role
  WHERE n.user_id = ngo AND n.active_flag AND n.role = 'NGO'
 ) THEN RAISE EXCEPTION 'ACTIVE_NGO_PROFILE_REQUIRED'; END IF;

 SELECT * INTO s FROM routing_private.snapshots
 WHERE snapshot_id = p_snapshot AND request_id = p_request AND ngo_id = ngo;
 IF NOT FOUND THEN RAISE EXCEPTION 'HISTORICAL_PLANNING_UNAVAILABLE'; END IF;

 -- A busy writer is an uncertain outcome. READ COMMITTED lets the evidence
 -- statement see commits made before the locks were acquired.
 horizon_end := routing_private.planning_horizon_end(s.cutoff, s.body);
 IF current_setting('transaction_isolation') <> 'read committed'
    OR NOT pg_try_advisory_xact_lock(hashtextextended('routing-snapshot-submission:' || p_snapshot::text, 0))
    OR NOT pg_try_advisory_xact_lock(hashtextextended('routing-ngo:' || ngo::text, 0)) THEN
  status := 'UNCONFIRMED';
 ELSE
  automatic_request := extensions.uuid_generate_v5(p_snapshot, 'geolock-worker-v1:authorize-auto-now');
  WITH candidates AS MATERIALIZED (
   SELECT c.candidate_id, c.digest FROM routing_private.candidates c WHERE c.snapshot_id = p_snapshot
  ), routes AS MATERIALIZED (
   SELECT b.route_id FROM routing_private.bindings b
   WHERE b.ngo_id = ngo AND b.candidate_id IN (SELECT candidate_id FROM candidates)
   UNION
   SELECT r.route_id FROM public.pickup_routes r WHERE r.ngo_user_id = ngo
     AND (r.matrix_id = s.matrix_id::text
          OR r.validation_reference IN (SELECT candidate_id::text FROM candidates))
  ), owner_receipts AS MATERIALIZED (
   SELECT r.request_id, r.result FROM routing_private.requests r
   WHERE r.ngo_id = ngo AND r.operation IN ('AUTHORIZE', 'AUTHORIZE_START')
  ), matched_receipts AS MATERIALIZED (
   SELECT r.* FROM owner_receipts r
   WHERE r.request_id IN (p_request, automatic_request)
      OR r.result->>'snapshot_id' = p_snapshot::text
      OR r.result->>'candidate_id' IN (SELECT candidate_id::text FROM candidates)
      OR r.result->>'route_id' IN (SELECT route_id::text FROM routes)
      OR (r.result->'route_ids') ?| ARRAY(SELECT route_id::text FROM routes)
      OR r.result->>'authorization_request_id' = automatic_request::text
  )
  SELECT
   ARRAY(SELECT candidate_id FROM candidates ORDER BY candidate_id) AS candidate_ids,
   ARRAY(SELECT c.candidate_id FROM candidates c WHERE EXISTS (
          SELECT FROM routing_private.validations v
          WHERE v.candidate_id = c.candidate_id AND v.candidate_digest = c.digest
        ) ORDER BY c.candidate_id) AS attested_candidate_ids,
   -- Stricter than attested: ANY validation row for any candidate, whatever its digest.
   EXISTS(SELECT FROM routing_private.validations v
          WHERE v.candidate_id IN (SELECT candidate_id FROM candidates)) AS any_validation,
   ARRAY(SELECT route_id FROM routes ORDER BY route_id) AS route_ids,
   ARRAY(SELECT r.request_id FROM owner_receipts r
         WHERE r.request_id IN (SELECT request_id FROM matched_receipts)
            OR r.request_id::text IN (SELECT result->>'authorization_request_id' FROM matched_receipts)
            OR r.result->>'authorization_request_id' IN (SELECT request_id::text FROM matched_receipts)
         ORDER BY r.request_id) AS receipt_request_ids,
   EXISTS(SELECT FROM owner_receipts r
          WHERE NOT EXISTS (
           SELECT FROM routing_private.snapshots other
           WHERE other.ngo_id = ngo AND other.snapshot_id <> p_snapshot
             AND (other.snapshot_id::text = r.result->>'snapshot_id'
                  OR EXISTS (SELECT FROM routing_private.candidates c
                    WHERE c.snapshot_id = other.snapshot_id
                      AND c.candidate_id::text = r.result->>'candidate_id'))
          )
         ) AS has_unresolved_receipt,
   EXISTS(SELECT FROM pg_trigger t
          WHERE t.tgrelid = 'routing_private.candidates'::regclass
            AND t.tgname = 'fence_expired_routing_candidate'
            AND t.tgfoid = 'routing_private.fence_expired_routing_candidate()'::regprocedure
            AND t.tgenabled = 'A') AS fence_enabled
  INTO evidence;

  checked_at := clock_timestamp();
  -- Terminal outcomes need: no route, no matched or unresolved receipt, the
  -- candidate fence enabled, a valid horizon and checked_at past it. Whether
  -- the snapshot was sealed no longer matters (P3-1): after horizon_end the
  -- fence refuses every candidate and the inner authorisation refuses every
  -- departure (p_depart_at > cutoff + horizon_minutes -> INVALID_DEPARTURE).
  status := CASE
   WHEN cardinality(evidence.route_ids) > 0 THEN 'COMMITTED_ROUTE'
   WHEN cardinality(evidence.receipt_request_ids) > 0 THEN 'UNCONFIRMED'
   WHEN evidence.has_unresolved_receipt OR NOT evidence.fence_enabled
     OR horizon_end IS NULL OR checked_at < horizon_end THEN
     CASE WHEN cardinality(evidence.candidate_ids) > 0 THEN 'CANDIDATE_EXISTS' ELSE 'UNCONFIRMED' END
   WHEN cardinality(evidence.candidate_ids) = 0 THEN 'EXPIRED_NO_COMMIT'
   -- P3-2: candidates exist but none was ever validated, and the horizon has
   -- strictly passed, so no departure can satisfy the inner authorisation.
   WHEN NOT evidence.any_validation AND cardinality(evidence.attested_candidate_ids) = 0
     AND checked_at > horizon_end THEN 'EXPIRED_UNATTESTED'
   ELSE 'CANDIDATE_EXISTS'
  END;
  evidence_body := jsonb_build_object(
   'candidate_ids', evidence.candidate_ids, 'attested_candidate_ids', evidence.attested_candidate_ids,
   'route_ids', evidence.route_ids, 'receipt_request_ids', evidence.receipt_request_ids
  );
 END IF;

 RETURN jsonb_build_object(
  'contract', 'geolock.historical-planning-recovery.v1', 'ngo_id', ngo,
  'request_id', p_request, 'snapshot_id', p_snapshot, 'outcome', status,
  'checked_at', coalesce(checked_at, clock_timestamp()), 'horizon_end', horizon_end
 ) || evidence_body;
END
$$;

-- CREATE OR REPLACE keeps the owner and ACL; restated so the result is exact.
REVOKE ALL ON FUNCTION public.get_my_historical_planning_recovery(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_my_historical_planning_recovery(uuid,uuid) TO authenticated;

-- Post-check inside the same transaction: any difference rolls everything back.
DO $check$
DECLARE f record;
BEGIN
 SELECT md5(replace(p.prosrc, E'\r', '')) AS body_md5, p.prosecdef, p.proconfig, pg_get_userbyid(p.proowner) AS owner
 INTO f FROM pg_proc p WHERE p.oid = 'public.get_my_historical_planning_recovery(uuid,uuid)'::regprocedure;
 IF f.body_md5 IS DISTINCT FROM '638669c78e8362ea2bbc8a31569a01ad'
    OR NOT f.prosecdef
    OR NOT (f.proconfig @> ARRAY['search_path=pg_catalog, pg_temp', 'TimeZone=UTC'])
    OR NOT has_function_privilege('authenticated', 'public.get_my_historical_planning_recovery(uuid,uuid)', 'EXECUTE')
    OR has_function_privilege('anon', 'public.get_my_historical_planning_recovery(uuid,uuid)', 'EXECUTE')
    OR has_function_privilege('service_role', 'public.get_my_historical_planning_recovery(uuid,uuid)', 'EXECUTE') THEN
  RAISE EXCEPTION 'PHASE3_POSTCHECK_FAILED';
 END IF;
END
$check$;
COMMIT;
