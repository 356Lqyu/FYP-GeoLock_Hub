-- Install atomically. The table lock drains inserts that began before the trigger.
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE routing_private.candidates IN ACCESS EXCLUSIVE MODE;

CREATE FUNCTION routing_private.planning_horizon_end(p_cutoff timestamptz, p_body jsonb)
RETURNS timestamptz
LANGUAGE plpgsql STABLE SET search_path TO pg_catalog, pg_temp
AS $$
DECLARE minutes numeric;
BEGIN
 minutes := (p_body #>> '{policy,horizon_minutes}')::numeric;
 IF isfinite(p_cutoff) AND minutes > 0 AND minutes <= 1440 THEN
  RETURN p_cutoff + make_interval(secs => (minutes * 60)::double precision);
 END IF;
 RETURN NULL;
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range OR datetime_field_overflow THEN
 RETURN NULL;
END
$$;

CREATE FUNCTION routing_private.fence_expired_routing_candidate()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp
AS $$
DECLARE horizon_end timestamptz;
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-snapshot-submission:' || NEW.snapshot_id::text, 0));
 SELECT routing_private.planning_horizon_end(s.cutoff, s.body) INTO horizon_end
 FROM routing_private.snapshots s WHERE s.snapshot_id = NEW.snapshot_id AND s.sealed_at IS NOT NULL;
 IF NOT FOUND OR horizon_end IS NULL THEN RAISE EXCEPTION 'SEALED_SNAPSHOT_REQUIRED'; END IF;
 IF clock_timestamp() >= horizon_end THEN RAISE EXCEPTION 'SNAPSHOT_EXPIRED'; END IF;
 RETURN NEW;
END
$$;

-- Exact replay returns the persisted candidate before INSERT, so it bypasses the trigger.
CREATE TRIGGER fence_expired_routing_candidate BEFORE INSERT ON routing_private.candidates
FOR EACH ROW EXECUTE FUNCTION routing_private.fence_expired_routing_candidate();
ALTER TABLE routing_private.candidates ENABLE ALWAYS TRIGGER fence_expired_routing_candidate;

CREATE FUNCTION public.get_my_historical_planning_recovery(p_request uuid, p_snapshot uuid)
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
  status := CASE
   WHEN cardinality(evidence.route_ids) > 0 THEN 'COMMITTED_ROUTE'
   WHEN cardinality(evidence.receipt_request_ids) > 0 THEN 'UNCONFIRMED'
   WHEN cardinality(evidence.candidate_ids) > 0 THEN 'CANDIDATE_EXISTS'
   WHEN evidence.has_unresolved_receipt OR NOT evidence.fence_enabled OR s.sealed_at IS NULL
     OR NOT EXISTS (SELECT FROM routing_private.matrices m WHERE m.matrix_id = s.matrix_id)
     OR horizon_end IS NULL OR checked_at < horizon_end THEN 'UNCONFIRMED'
   ELSE 'EXPIRED_NO_COMMIT'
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

REVOKE ALL ON FUNCTION routing_private.planning_horizon_end(timestamptz,jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.fence_expired_routing_candidate() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_historical_planning_recovery(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_my_historical_planning_recovery(uuid,uuid) TO authenticated;
COMMIT;
