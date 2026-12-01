-- Run only on NEW KLSEL (ppwmdsyoesvhgmqiaoxa) with authorized read access.
-- A lock sample is evidence of activity when present. Its absence is inconclusive.
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '10s';

WITH target AS (
    SELECT
        '55309994-ce53-400b-a594-760a80717f9f'::uuid AS snapshot_id,
        'd43bac19-1cd9-4d5f-8b60-6c65e90927b6'::uuid AS request_id,
        'd43bac19-1cd9-4d5f-8b60-c6c5e90927b6'::uuid AS alternate_request_id,
        '438287ff-1789-5499-a847-45ab4ba0c185'::uuid AS candidate_request_id,
        '2b75be3b-ffa9-5f18-9737-f4edc8b47890'::uuid AS automatic_request_id
), snapshot AS (
    SELECT s.snapshot_id, s.request_id, s.ngo_id, s.policy_id, s.cutoff, s.sealed_at,
           s.matrix_id,
           s.cutoff + make_interval(mins => (s.body->'policy'->>'horizon_minutes')::int)
               AS horizon_end
    FROM routing_private.snapshots s JOIN target t USING (snapshot_id)
), request_id_lookup AS (
    SELECT r.request_id, EXISTS (SELECT FROM snapshot) AS owner_scope_confirmed,
           ARRAY (
               SELECT other.snapshot_id
               FROM snapshot s JOIN routing_private.snapshots other USING (ngo_id)
               WHERE other.request_id = r.request_id
               ORDER BY other.snapshot_id
           ) AS snapshot_ids_for_same_ngo
    FROM target t
    CROSS JOIN LATERAL (VALUES (t.request_id), (t.alternate_request_id)) r(request_id)
), candidates AS (
    SELECT c.candidate_id, c.snapshot_id, c.request_id, c.created_at,
           c.snapshot_id = s.snapshot_id AS snapshot_matches,
           c.body->'plan'->>'method' AS method,
           c.body->'plan'->>'feasible' AS feasible,
           EXISTS (
               SELECT FROM routing_private.validations v
               WHERE v.candidate_id = c.candidate_id AND v.candidate_digest = c.digest
           ) AS attested
    FROM snapshot s CROSS JOIN target t
    JOIN routing_private.candidates c
      ON c.snapshot_id = t.snapshot_id OR c.request_id = t.candidate_request_id
), initial_route_ids AS (
    SELECT b.route_id FROM routing_private.bindings b
    JOIN snapshot s USING (ngo_id)
    WHERE b.candidate_id IN (SELECT candidate_id FROM candidates)
    UNION
    SELECT p.route_id FROM public.pickup_routes p
    JOIN snapshot s ON p.ngo_user_id = s.ngo_id
    WHERE p.matrix_id = s.matrix_id::text
       OR p.validation_reference IN (SELECT candidate_id::text FROM candidates)
), receipt_matches AS (
    SELECT r.request_id, r.operation, r.result
    FROM snapshot s CROSS JOIN target t
    JOIN routing_private.requests r ON r.operation IN ('AUTHORIZE', 'AUTHORIZE_START')
    WHERE r.ngo_id = s.ngo_id AND (
        r.request_id IN (s.request_id, t.request_id, t.alternate_request_id, t.automatic_request_id)
        OR r.result->>'snapshot_id' = s.snapshot_id::text
        OR r.result->>'candidate_id' IN (SELECT candidate_id::text FROM candidates)
        OR r.result->>'route_id' IN (SELECT route_id::text FROM initial_route_ids)
        OR coalesce(r.result->'route_ids', '[]'::jsonb) ?|
           ARRAY(SELECT route_id::text FROM initial_route_ids)
        OR r.result->>'authorization_request_id' = t.automatic_request_id::text
    )
), receipts AS (
    SELECT r.request_id, r.operation, r.result->>'candidate_id' AS candidate_id,
           r.result->>'snapshot_id' AS snapshot_id, r.result->>'route_id' AS route_id,
           r.result->'route_ids' AS route_ids,
           r.result->>'authorization_request_id' AS authorization_request_id,
           r.result->>'started_at' AS started_at
    FROM snapshot s JOIN routing_private.requests r USING (ngo_id)
    WHERE r.operation IN ('AUTHORIZE', 'AUTHORIZE_START') AND (
        r.request_id IN (SELECT request_id FROM receipt_matches)
        OR r.request_id::text IN (SELECT result->>'authorization_request_id' FROM receipt_matches)
        OR r.result->>'authorization_request_id' IN (SELECT request_id::text FROM receipt_matches)
    )
), route_ids AS (
    SELECT route_id::text FROM initial_route_ids
    UNION SELECT route_id FROM receipts WHERE route_id IS NOT NULL
    UNION SELECT jsonb_array_elements_text(route_ids) FROM receipts
), routes AS (
    SELECT ids.route_id, p.route_id IS NOT NULL AS route_exists, p.route_status,
           p.authorised_at, b.candidate_id, b.started_at, b.closed_at,
           (SELECT count(*) FROM public.active_task_route_assignments a
            WHERE a.route_id = p.route_id) AS active_task_assignments
    FROM route_ids ids CROSS JOIN snapshot s
    LEFT JOIN public.pickup_routes p ON p.route_id::text = ids.route_id AND p.ngo_user_id = s.ngo_id
    LEFT JOIN routing_private.bindings b ON b.route_id::text = ids.route_id AND b.ngo_id = s.ngo_id
), lock_keys AS (
    SELECT 'ngo_routing' AS scope, hashtextextended('routing-ngo:' || s.ngo_id::text, 0) AS key
    FROM snapshot s
    UNION ALL
    SELECT 'candidate_submission', hashtextextended('routing-candidate:' || t.candidate_request_id::text, 0)
    FROM target t
), sampled_locks AS (
    SELECT k.scope, l.granted
    FROM lock_keys k JOIN pg_catalog.pg_locks l
      ON l.locktype = 'advisory' AND l.objsubid = 1
      AND l.classid::bigint = ((k.key >> 32) & 4294967295::bigint)
      AND l.objid::bigint = (k.key & 4294967295::bigint)
    WHERE l.database = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
)
SELECT jsonb_build_object(
    'checked_at', statement_timestamp(),
    'snapshot', (
        SELECT to_jsonb(s) - 'ngo_id' || jsonb_build_object(
            'matches_device_request', s.request_id = t.request_id,
            'horizon_expired', s.horizon_end < statement_timestamp()
        )
        FROM snapshot s CROSS JOIN target t
    ),
    'request_id_lookup', (SELECT jsonb_agg(to_jsonb(r)) FROM request_id_lookup r),
    'candidates', coalesce((SELECT jsonb_agg(to_jsonb(c)) FROM candidates c), '[]'::jsonb),
    'routes_and_bindings', coalesce((SELECT jsonb_agg(to_jsonb(r)) FROM routes r), '[]'::jsonb),
    'receipts', coalesce((SELECT jsonb_agg(to_jsonb(r)) FROM receipts r), '[]'::jsonb),
    'sampled_locks', coalesce((SELECT jsonb_agg(to_jsonb(l)) FROM sampled_locks l), '[]'::jsonb)
);

ROLLBACK;
