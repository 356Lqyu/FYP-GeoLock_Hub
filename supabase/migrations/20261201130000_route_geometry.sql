-- GeoLock Hub: verified road geometry for Proposed and Active Route Details
-- (local implementation, not deployed).
--
-- Additive only. No existing route, candidate, matrix, claim or reconciliation function,
-- table or contract is changed.
--
--   routing_private.matrix_arc_paths      one row per directed matrix arc: the exact edge-ID
--                                         path the routing worker's own Dijkstra selected for
--                                         that matrix cell. Never part of the matrix body or
--                                         digest chain; display only.
--   public.store_routing_matrix_paths     worker-only (geolock_graph_worker), idempotent,
--                                         all-or-nothing. Every off-diagonal arc of the
--                                         matrix's node_order is required. Each path must be
--                                         directed-continuous over existing edges, start and
--                                         end at the arc's nodes, use only active nodes of
--                                         the matrix's network snapshot (= the graph's
--                                         coverage snapshot), and its summed road_km and
--                                         travel_minutes (PG REAL output, as the worker read
--                                         them) must equal the matrix cell exactly.
--   public.get_my_route_geometry          owner-scoped Active Route geometry.
--   public.get_my_candidate_geometry      owner-scoped Proposed Route geometry.
--
-- Privacy: a leg carries points only when both of its ends are visible. The depot is the
-- caller's own and is always visible; a pickup end is visible only when the existing
-- private-location gate routing_private.coord_location_allowed(claim) allows it (claim
-- ACTIVE, lease ACTIVE and unexpired, listing CLAIMED and unexpired, caller is the active
-- owning NGO). Otherwise the leg is HIDDEN: no points, no distance, no duration.
-- A route that is not authorized (closed, cancelled, changed vehicle or candidate, not
-- validated) returns no legs at all.
--
-- Drift: every read re-checks the stored path against the live road network (edges,
-- costs, continuity, active nodes) and the active operational snapshot. Any difference
-- makes the leg UNAVAILABLE. Routes planned before this migration have no stored paths:
-- every visible leg is UNAVAILABLE and the app shows markers only.
--
-- Deploy this migration BEFORE the routing worker update: the worker's runtime check
-- requires EXECUTE on every allowlisted RPC.
-- Rollback: 20261201130000_route_geometry.rollback.sql
BEGIN;

DO $guard$
BEGIN
  IF to_regclass('routing_private.matrix_arc_paths') IS NOT NULL
  OR to_regprocedure('public.store_routing_matrix_paths(uuid,jsonb)') IS NOT NULL
  OR to_regprocedure('public.get_my_route_geometry(uuid)') IS NOT NULL
  OR to_regprocedure('public.get_my_candidate_geometry(uuid)') IS NOT NULL THEN
    RAISE EXCEPTION 'ROUTE_GEOMETRY_ALREADY_APPLIED';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='geolock_graph_worker')
  OR NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN
    RAISE EXCEPTION 'ROUTE_GEOMETRY_UNEXPECTED_BASE: geolock_graph_worker or authenticated role missing';
  END IF;
  -- Reviewed deployed bodies (CR characters removed; NEW KLSEL stores CRLF).
  IF md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.coord_location_allowed(uuid)'::regprocedure),chr(13),''))
       <> '87ea11e221d177d8abd03fe254a9ef37'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.coord_checkpoint(uuid)'::regprocedure),chr(13),''))
       <> '7c1a23998d4c0f8eabe0d304deb6981c'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.worker(text)'::regprocedure),chr(13),''))
       <> '9fce37c17364e88eb1e2101be042a822'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='public.geolock_active_road_snapshot()'::regprocedure),chr(13),''))
       <> '05ce5f7fce2666e732bff0fda29127a8'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='fleet_private.road_node_key(text)'::regprocedure),chr(13),''))
       <> '9ce80356f48ab77f881476eef1a75e6a'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='public.store_routing_matrix(uuid,uuid,jsonb)'::regprocedure),chr(13),''))
       <> 'bccccc76068912ae1d3cbff42a18964f' THEN
    RAISE EXCEPTION 'ROUTE_GEOMETRY_UNEXPECTED_BASE: a reviewed routing function differs';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns WHERE
        (table_schema='public' AND table_name='road_network_edges' AND column_name IN ('edge_id','source_node','target_node','road_km','travel_minutes'))
     OR (table_schema='public' AND table_name='road_network_nodes' AND column_name IN ('osm_node_id','network_snapshot_id','latitude','longitude','active_flag'))
     OR (table_schema='routing_private' AND table_name='matrices' AND column_name IN ('matrix_id','graph_id','body'))
     OR (table_schema='routing_private' AND table_name='graphs' AND column_name IN ('graph_id','coverage_snapshot'))
     OR (table_schema='routing_private' AND table_name='snapshots' AND column_name IN ('snapshot_id','ngo_id','matrix_id'))
     OR (table_schema='routing_private' AND table_name='candidates' AND column_name IN ('candidate_id','snapshot_id','body','digest'))
     OR (table_schema='routing_private' AND table_name='bindings' AND column_name IN ('route_id','candidate_id','ngo_id','vehicle_id','closed_at'))
     OR (table_schema='routing_private' AND table_name='items' AND column_name IN ('route_id','task_id','ordinal','collected_at','released_at'))
     OR (table_schema='routing_private' AND table_name='deferred_stops' AND column_name IN ('route_id','task_id','status'))
     OR (table_schema='public' AND table_name='pickup_tasks' AND column_name IN ('task_id','claim_id','ngo_user_id','pickup_road_node_id'))
     OR (table_schema='public' AND table_name='vehicles' AND column_name IN ('vehicle_id','depot_road_node_id'))) <> 41 THEN
    RAISE EXCEPTION 'ROUTE_GEOMETRY_UNEXPECTED_BASE: a road-network or routing column is missing';
  END IF;
END $guard$;

CREATE TABLE routing_private.matrix_arc_paths (
  matrix_id uuid NOT NULL REFERENCES routing_private.matrices(matrix_id) ON DELETE CASCADE,
  from_node text NOT NULL,
  to_node text NOT NULL,
  edge_ids integer[] NOT NULL,
  distance_km numeric NOT NULL,
  travel_minutes numeric NOT NULL,
  edges_digest text NOT NULL,
  network_snapshot_id text NOT NULL,
  stored_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (matrix_id, from_node, to_node),
  CHECK (from_node <> to_node),
  CHECK (cardinality(edge_ids) BETWEEN 1 AND 20000),
  CHECK (distance_km > 0 AND travel_minutes > 0)
);
ALTER TABLE routing_private.matrix_arc_paths ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE routing_private.matrix_arc_paths FROM PUBLIC;
DO $t$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN REVOKE ALL ON TABLE routing_private.matrix_arc_paths FROM anon; END IF;
  REVOKE ALL ON TABLE routing_private.matrix_arc_paths FROM authenticated;
END $t$;

-- Live check of one stored path. ok is true only when every edge exists exactly once, the
-- path is directed-continuous from p_from to p_to, and every node on it is an active node of
-- p_snapshot. Costs are summed as the worker read them (REAL -> numeric, 6 significant
-- digits, the graph's PG_REAL_OUTPUT_0 profile). The digest fingerprints the edges.
CREATE FUNCTION routing_private.arc_path_check(p_edges integer[], p_from text, p_to text, p_snapshot text)
 RETURNS TABLE(ok boolean, km numeric, minutes numeric, digest text)
 LANGUAGE sql STABLE SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  WITH p AS (
    SELECT x.ord, x.edge_id, e.source_node, e.target_node,
           e.road_km::numeric AS km, e.travel_minutes::numeric AS mins,
           lag(e.target_node) OVER (ORDER BY x.ord) AS prev_target,
           (SELECT count(*) FROM public.road_network_edges d WHERE d.edge_id = x.edge_id) AS copies
      FROM unnest(p_edges) WITH ORDINALITY AS x(edge_id, ord)
      LEFT JOIN public.road_network_edges e ON e.edge_id = x.edge_id
  )
  SELECT coalesce(
           cardinality(p_edges) BETWEEN 1 AND 20000
           AND count(*) = cardinality(p_edges)
           AND bool_and(p.copies = 1)
           AND bool_and(p.ord = 1 OR p.source_node = p.prev_target)
           AND max(p.source_node) FILTER (WHERE p.ord = 1) = fleet_private.road_node_key(p_from)
           AND max(p.target_node) FILTER (WHERE p.ord = cardinality(p_edges)) = fleet_private.road_node_key(p_to)
           AND bool_and(EXISTS (SELECT 1 FROM public.road_network_nodes n
                                 WHERE n.osm_node_id = p.target_node AND n.network_snapshot_id = p_snapshot AND n.active_flag))
           AND EXISTS (SELECT 1 FROM public.road_network_nodes n
                        WHERE n.osm_node_id = fleet_private.road_node_key(p_from) AND n.network_snapshot_id = p_snapshot AND n.active_flag),
           false),
         sum(p.km), sum(p.mins),
         md5(string_agg(concat_ws(':', p.edge_id, p.source_node, p.target_node, p.km, p.mins), ',' ORDER BY p.ord))
    FROM p
$function$;

CREATE FUNCTION public.store_routing_matrix_paths(p_matrix uuid, p_paths jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  m routing_private.matrices%rowtype;
  g routing_private.graphs%rowtype;
  snap text; n integer; a jsonb; fr text; tt text; i integer; j integer;
  edges integer[]; chk record; existing jsonb; incoming jsonb;
  arcs routing_private.matrix_arc_paths[] := '{}';
BEGIN
  PERFORM routing_private.worker('geolock_graph_worker');
  IF p_matrix IS NULL OR jsonb_typeof(p_paths) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'INVALID_ROUTE_PATHS';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('routing-matrix-paths:'||p_matrix::text, 0));
  SELECT * INTO m FROM routing_private.matrices WHERE matrix_id = p_matrix;
  IF NOT FOUND THEN RAISE EXCEPTION 'MATRIX_NOT_FOUND'; END IF;
  SELECT * INTO STRICT g FROM routing_private.graphs WHERE graph_id = m.graph_id;
  snap := m.body->>'network_snapshot_id';
  IF snap IS NULL OR snap IS DISTINCT FROM g.coverage_snapshot THEN
    RAISE EXCEPTION 'ROUTE_PATH_GRAPH_MISMATCH';
  END IF;
  n := jsonb_array_length(m.body->'node_order');
  IF jsonb_array_length(p_paths) <> n*(n-1) THEN RAISE EXCEPTION 'ROUTE_PATH_COVERAGE'; END IF;

  -- Shape: [from_node, to_node, [edge_id, ...]] with positive 32-bit integer edge IDs.
  FOR a IN SELECT value FROM jsonb_array_elements(p_paths) LOOP
    IF jsonb_typeof(a) IS DISTINCT FROM 'array' OR jsonb_array_length(a) <> 3
    OR jsonb_typeof(a->0) <> 'string' OR jsonb_typeof(a->1) <> 'string' OR jsonb_typeof(a->2) <> 'array'
    OR jsonb_array_length(a->2) NOT BETWEEN 1 AND 20000
    OR EXISTS (SELECT 1 FROM jsonb_array_elements(a->2) v
                WHERE jsonb_typeof(v) <> 'number' OR v::text !~ '^[1-9][0-9]{0,9}$' OR v::text::numeric > 2147483647) THEN
      RAISE EXCEPTION 'INVALID_ROUTE_PATHS';
    END IF;
  END LOOP;
  -- Exact coverage: every ordered pair of distinct matrix nodes exactly once.
  IF (SELECT count(DISTINCT (x->>0, x->>1)) FROM jsonb_array_elements(p_paths) x) <> n*(n-1)
  OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_paths) x
              WHERE x->>0 = x->>1
                 OR NOT (m.body->'node_order') ? (x->>0)
                 OR NOT (m.body->'node_order') ? (x->>1)) THEN
    RAISE EXCEPTION 'ROUTE_PATH_COVERAGE';
  END IF;

  -- Idempotent: the identical set returns its size; anything else conflicts.
  incoming := (SELECT jsonb_agg(jsonb_build_array(x->>0, x->>1, x->2) ORDER BY x->>0, x->>1) FROM jsonb_array_elements(p_paths) x);
  IF EXISTS (SELECT 1 FROM routing_private.matrix_arc_paths WHERE matrix_id = p_matrix) THEN
    existing := (SELECT jsonb_agg(jsonb_build_array(from_node, to_node, to_jsonb(edge_ids)) ORDER BY from_node, to_node)
                   FROM routing_private.matrix_arc_paths WHERE matrix_id = p_matrix);
    IF existing IS DISTINCT FROM incoming THEN RAISE EXCEPTION 'REQUEST_CONFLICT'; END IF;
    RETURN n*(n-1);
  END IF;

  FOR a IN SELECT value FROM jsonb_array_elements(incoming) LOOP
    fr := a->>0; tt := a->>1;
    edges := ARRAY(SELECT v::text::integer FROM jsonb_array_elements(a->2) WITH ORDINALITY AS e(v, k) ORDER BY k);
    SELECT ordinality::integer-1 INTO i FROM jsonb_array_elements_text(m.body->'node_order') WITH ORDINALITY WHERE value = fr;
    SELECT ordinality::integer-1 INTO j FROM jsonb_array_elements_text(m.body->'node_order') WITH ORDINALITY WHERE value = tt;
    IF m.body->'arc_status'->i->>j IS DISTINCT FROM 'AVAILABLE' THEN RAISE EXCEPTION 'ROUTE_PATH_REJECTED'; END IF;
    SELECT * INTO chk FROM routing_private.arc_path_check(edges, fr, tt, snap);
    IF chk.ok IS NOT TRUE
    OR chk.km IS DISTINCT FROM (m.body->'distance_km'->i->>j)::numeric
    OR chk.minutes IS DISTINCT FROM (m.body->'travel_minutes'->i->>j)::numeric THEN
      RAISE EXCEPTION 'ROUTE_PATH_REJECTED';
    END IF;
    arcs := arcs || ROW(p_matrix, fr, tt, edges, chk.km, chk.minutes, chk.digest, snap, clock_timestamp())::routing_private.matrix_arc_paths;
  END LOOP;
  INSERT INTO routing_private.matrix_arc_paths SELECT * FROM unnest(arcs);
  RETURN n*(n-1);
END
$function$;

-- One display leg. Points are returned only when p_visible and the stored path still
-- verifies against the live network and the active snapshot.
CREATE FUNCTION routing_private.geometry_leg(p_matrix uuid, p_from text, p_to text, p_visible boolean,
  p_kind text, p_seq integer, p_from_task uuid, p_to_task uuid)
 RETURNS jsonb
 LANGUAGE plpgsql STABLE SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE a routing_private.matrix_arc_paths%rowtype; chk record; pts jsonb; base jsonb;
BEGIN
  base := jsonb_build_object('seq', p_seq, 'kind', p_kind, 'from_task_id', p_from_task, 'to_task_id', p_to_task);
  IF p_visible IS NOT TRUE THEN RETURN base || '{"status":"HIDDEN"}'; END IF;
  IF p_from IS NULL OR p_to IS NULL THEN RETURN base || '{"status":"UNAVAILABLE"}'; END IF;
  IF p_from = p_to THEN RETURN base || '{"status":"SAME_LOCATION"}'; END IF;
  SELECT * INTO a FROM routing_private.matrix_arc_paths WHERE matrix_id = p_matrix AND from_node = p_from AND to_node = p_to;
  IF NOT FOUND OR a.network_snapshot_id IS DISTINCT FROM public.geolock_active_road_snapshot() THEN
    RETURN base || '{"status":"UNAVAILABLE"}';
  END IF;
  SELECT * INTO chk FROM routing_private.arc_path_check(a.edge_ids, p_from, p_to, a.network_snapshot_id);
  IF chk.ok IS NOT TRUE OR chk.digest IS DISTINCT FROM a.edges_digest
  OR chk.km IS DISTINCT FROM a.distance_km OR chk.minutes IS DISTINCT FROM a.travel_minutes THEN
    RETURN base || '{"status":"UNAVAILABLE"}';
  END IF;
  SELECT jsonb_agg(jsonb_build_array(trim_scale(round(n.latitude::numeric, 6)), trim_scale(round(n.longitude::numeric, 6))) ORDER BY p.k) INTO pts
    FROM (SELECT 0::bigint AS k, fleet_private.road_node_key(p_from) AS node
          UNION ALL
          SELECT x.k, e.target_node FROM unnest(a.edge_ids) WITH ORDINALITY AS x(edge_id, k)
            JOIN public.road_network_edges e ON e.edge_id = x.edge_id) p
    JOIN public.road_network_nodes n ON n.osm_node_id = p.node;
  IF jsonb_array_length(pts) <> cardinality(a.edge_ids) + 1 THEN RETURN base || '{"status":"UNAVAILABLE"}'; END IF;
  RETURN base || jsonb_build_object('status', 'VERIFIED', 'distance_km', a.distance_km,
                                    'travel_minutes', a.travel_minutes, 'points', pts);
END
$function$;

CREATE FUNCTION routing_private.geometry_status(p_legs jsonb, p_stored boolean)
 RETURNS text LANGUAGE sql IMMUTABLE SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  SELECT CASE
    WHEN NOT p_stored THEN 'UNAVAILABLE'
    WHEN NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_legs) l WHERE l->>'status' NOT IN ('VERIFIED','SAME_LOCATION')) THEN 'VERIFIED'
    WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(p_legs) l WHERE l->>'status' = 'VERIFIED') THEN 'PARTIAL'
    WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(p_legs) l WHERE l->>'status' = 'HIDDEN') THEN 'HIDDEN'
    ELSE 'UNAVAILABLE' END
$function$;

-- Active Route geometry: travelled legs (depot -> collected stops in collection order, and
-- back to the depot after a later depot checkpoint), remaining legs in exactly the order of
-- routing_private.project_remaining (origin = last collected stop by ordinal, or the depot
-- after a later checkpoint; stops not collected, released or deferred, by ordinal), then the
-- return to the vehicle's depot.
CREATE FUNCTION public.get_my_route_geometry(p_route uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  ngo uuid := auth.uid();
  b routing_private.bindings%rowtype; r public.pickup_routes%rowtype; s routing_private.snapshots%rowtype;
  depot text; authorized boolean; stored boolean; base jsonb; legs jsonb := '[]'; seq integer := 0;
  node text; node_task uuid; node_visible boolean; vis boolean; x record; last_collected timestamptz;
BEGIN
  IF ngo IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.ngo_profiles n WHERE n.user_id = ngo AND n.active_flag) THEN
    RAISE EXCEPTION 'ACTIVE_NGO_ONLY';
  END IF;
  SELECT * INTO b FROM routing_private.bindings WHERE route_id = p_route AND ngo_id = ngo;
  IF NOT FOUND THEN RAISE EXCEPTION 'OWNED_MANAGED_ROUTE_NOT_FOUND'; END IF;
  SELECT * INTO STRICT r FROM public.pickup_routes WHERE route_id = p_route;
  -- Same authority as get_my_authorized_route.
  authorized := b.closed_at IS NULL AND r.ngo_user_id = ngo AND r.vehicle_id = b.vehicle_id
    AND r.validation_reference = b.candidate_id::text AND r.route_status IN ('AUTHORISED','IN_PROGRESS')
    AND EXISTS (SELECT 1 FROM routing_private.candidates c JOIN routing_private.validations v USING (candidate_id)
                  JOIN routing_private.snapshots sn USING (snapshot_id)
                 WHERE c.candidate_id = b.candidate_id AND v.candidate_digest = c.digest AND r.matrix_id = sn.matrix_id::text);
  SELECT sn.* INTO STRICT s FROM routing_private.candidates c JOIN routing_private.snapshots sn USING (snapshot_id)
   WHERE c.candidate_id = b.candidate_id;
  base := jsonb_build_object('contract', 'geolock.route-geometry.v1', 'ngo_id', ngo, 'route_id', p_route,
    'candidate_id', b.candidate_id, 'snapshot_id', s.snapshot_id, 'vehicle_id', b.vehicle_id, 'server_now', clock_timestamp());
  IF NOT authorized THEN
    RETURN base || jsonb_build_object('geometry_status', 'HIDDEN', 'legs', '[]'::jsonb);
  END IF;
  stored := EXISTS (SELECT 1 FROM routing_private.matrix_arc_paths WHERE matrix_id = s.matrix_id);
  SELECT v.depot_road_node_id INTO depot FROM public.vehicles v WHERE v.vehicle_id = b.vehicle_id;

  -- Travelled.
  node := depot; node_task := NULL; node_visible := true;
  FOR x IN SELECT i.task_id, t.pickup_road_node_id AS node, t.claim_id, t.ngo_user_id
             FROM routing_private.items i JOIN public.pickup_tasks t USING (task_id)
            WHERE i.route_id = p_route AND i.collected_at IS NOT NULL
            ORDER BY i.collected_at, i.ordinal LOOP
    vis := x.ngo_user_id = ngo AND routing_private.coord_location_allowed(x.claim_id);
    seq := seq + 1;
    legs := legs || routing_private.geometry_leg(s.matrix_id, node, x.node, node_visible AND vis, 'TRAVELLED', seq, node_task, x.task_id);
    node := x.node; node_task := x.task_id; node_visible := vis;
  END LOOP;
  SELECT max(collected_at) INTO last_collected FROM routing_private.items WHERE route_id = p_route;
  IF routing_private.coord_checkpoint(p_route) > coalesce(last_collected, '-infinity') THEN
    IF node_task IS NOT NULL THEN
      seq := seq + 1;
      legs := legs || routing_private.geometry_leg(s.matrix_id, node, depot, node_visible, 'TRAVELLED', seq, node_task, NULL);
    END IF;
    node := depot; node_task := NULL; node_visible := true;
  ELSE
    -- Remaining origin, as project_remaining: last collected stop by ordinal.
    SELECT i.task_id, t.pickup_road_node_id, t.ngo_user_id = ngo AND routing_private.coord_location_allowed(t.claim_id)
      INTO node_task, node, node_visible
      FROM routing_private.items i JOIN public.pickup_tasks t USING (task_id)
     WHERE i.route_id = p_route AND i.collected_at IS NOT NULL ORDER BY i.ordinal DESC LIMIT 1;
    IF NOT FOUND THEN node := depot; node_task := NULL; node_visible := true; END IF;
  END IF;

  -- Remaining.
  FOR x IN SELECT i.task_id, t.pickup_road_node_id AS node, t.claim_id, t.ngo_user_id
             FROM routing_private.items i JOIN public.pickup_tasks t USING (task_id)
            WHERE i.route_id = p_route AND i.released_at IS NULL AND i.collected_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM routing_private.deferred_stops d
                               WHERE d.route_id = i.route_id AND d.task_id = i.task_id AND d.status = 'DEFERRED')
            ORDER BY i.ordinal LOOP
    vis := x.ngo_user_id = ngo AND routing_private.coord_location_allowed(x.claim_id);
    seq := seq + 1;
    legs := legs || routing_private.geometry_leg(s.matrix_id, node, x.node, node_visible AND vis, 'REMAINING', seq, node_task, x.task_id);
    node := x.node; node_task := x.task_id; node_visible := vis;
  END LOOP;
  IF node_task IS NOT NULL THEN
    seq := seq + 1;
    legs := legs || routing_private.geometry_leg(s.matrix_id, node, depot, node_visible, 'RETURN', seq, node_task, NULL);
  END IF;

  RETURN base || jsonb_build_object('geometry_status', routing_private.geometry_status(legs, stored),
    'depot_road_node_id', depot, 'legs', legs);
END
$function$;

-- Proposed Route geometry: for each vehicle route of the candidate's plan, the legs
-- start_node -> stops (plan order) -> end_node.
CREATE FUNCTION public.get_my_candidate_geometry(p_candidate uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  ngo uuid := auth.uid();
  c routing_private.candidates%rowtype; s routing_private.snapshots%rowtype;
  stored boolean; routes jsonb := '[]'; legs jsonb; all_legs jsonb := '[]'; route jsonb; stop jsonb;
  seq integer; node text; node_task uuid; node_visible boolean; vis boolean; task uuid;
BEGIN
  IF ngo IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.ngo_profiles n WHERE n.user_id = ngo AND n.active_flag) THEN
    RAISE EXCEPTION 'ACTIVE_NGO_ONLY';
  END IF;
  SELECT * INTO c FROM routing_private.candidates WHERE candidate_id = p_candidate;
  IF FOUND THEN SELECT * INTO s FROM routing_private.snapshots WHERE snapshot_id = c.snapshot_id; END IF;
  IF c.candidate_id IS NULL OR s.ngo_id IS DISTINCT FROM ngo THEN RAISE EXCEPTION 'CANDIDATE_NOT_FOUND'; END IF;
  stored := s.matrix_id IS NOT NULL AND EXISTS (SELECT 1 FROM routing_private.matrix_arc_paths WHERE matrix_id = s.matrix_id);
  FOR route IN SELECT value FROM jsonb_array_elements(coalesce(c.body->'plan'->'routes', '[]')) LOOP
    legs := '[]'; seq := 0;
    node := route->>'start_node_id'; node_task := NULL; node_visible := true;
    FOR stop IN SELECT value FROM jsonb_array_elements(coalesce(route->'stops', '[]')) LOOP
      task := (stop->>'task_id')::uuid;
      vis := EXISTS (SELECT 1 FROM public.pickup_tasks t
                      WHERE t.task_id = task AND t.ngo_user_id = ngo AND routing_private.coord_location_allowed(t.claim_id));
      seq := seq + 1;
      legs := legs || routing_private.geometry_leg(s.matrix_id, node, stop->>'road_node_id', node_visible AND vis, 'PLANNED', seq, node_task, task);
      node := stop->>'road_node_id'; node_task := task; node_visible := vis;
    END LOOP;
    seq := seq + 1;
    legs := legs || routing_private.geometry_leg(s.matrix_id, node, route->>'end_node_id', node_visible, 'RETURN', seq, node_task, NULL);
    routes := routes || jsonb_build_array(jsonb_build_object('vehicle_id', route->>'vehicle_id',
      'start_node_id', route->>'start_node_id', 'end_node_id', route->>'end_node_id',
      'geometry_status', routing_private.geometry_status(legs, stored), 'legs', legs));
    all_legs := all_legs || legs;
  END LOOP;
  RETURN jsonb_build_object('contract', 'geolock.candidate-geometry.v1', 'ngo_id', ngo, 'candidate_id', p_candidate,
    'snapshot_id', s.snapshot_id, 'server_now', clock_timestamp(),
    'geometry_status', routing_private.geometry_status(all_legs, stored), 'routes', routes);
END
$function$;

REVOKE ALL ON FUNCTION routing_private.arc_path_check(integer[],text,text,text) FROM PUBLIC;
REVOKE ALL ON FUNCTION routing_private.geometry_leg(uuid,text,text,boolean,text,integer,uuid,uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION routing_private.geometry_status(jsonb,boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.store_routing_matrix_paths(uuid,jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_my_route_geometry(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_my_candidate_geometry(uuid) FROM PUBLIC;
DO $g$ DECLARE r text; BEGIN
  FOREACH r IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION routing_private.arc_path_check(integer[],text,text,text) FROM %I', r);
      EXECUTE format('REVOKE ALL ON FUNCTION routing_private.geometry_leg(uuid,text,text,boolean,text,integer,uuid,uuid) FROM %I', r);
      EXECUTE format('REVOKE ALL ON FUNCTION routing_private.geometry_status(jsonb,boolean) FROM %I', r);
      EXECUTE format('REVOKE ALL ON FUNCTION public.store_routing_matrix_paths(uuid,jsonb) FROM %I', r);
      EXECUTE format('REVOKE ALL ON FUNCTION public.get_my_route_geometry(uuid) FROM %I', r);
      EXECUTE format('REVOKE ALL ON FUNCTION public.get_my_candidate_geometry(uuid) FROM %I', r);
    END IF;
  END LOOP;
END $g$;
GRANT EXECUTE ON FUNCTION public.store_routing_matrix_paths(uuid,jsonb) TO geolock_graph_worker;
GRANT EXECUTE ON FUNCTION public.get_my_route_geometry(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_candidate_geometry(uuid) TO authenticated;

DO $check$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['anon','authenticated','service_role','geolock_planner','geolock_validator','geolock_route_resolver'] LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r)
       AND has_function_privilege(r, 'public.store_routing_matrix_paths(uuid,jsonb)', 'EXECUTE') THEN
      RAISE EXCEPTION 'ROUTE_GEOMETRY_GRANTS_UNEXPECTED: % can store paths', r;
    END IF;
  END LOOP;
  FOREACH r IN ARRAY ARRAY['anon','geolock_graph_worker','geolock_planner','geolock_validator'] LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r)
       AND (has_function_privilege(r, 'public.get_my_route_geometry(uuid)', 'EXECUTE')
         OR has_function_privilege(r, 'public.get_my_candidate_geometry(uuid)', 'EXECUTE')) THEN
      RAISE EXCEPTION 'ROUTE_GEOMETRY_GRANTS_UNEXPECTED: % can read geometry', r;
    END IF;
  END LOOP;
  IF NOT has_function_privilege('geolock_graph_worker', 'public.store_routing_matrix_paths(uuid,jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'ROUTE_GEOMETRY_GRANTS_UNEXPECTED: worker cannot store paths';
  END IF;
END $check$;

COMMIT;
