-- Star road graph for the local E2E copy: hub node 1000 plus a pair of one-way edges
-- i->1000 and 1000->i (1 km, 2.5 min) for every existing node. Every matrix arc a->b is
-- then the two-edge path a->1000->b of exactly 2 km / 5 min, which equals every local
-- matrix cell. Also a slow detour node 999 used by the cost-mismatch tests.
\set ON_ERROR_STOP on
SET session_replication_role=replica; -- the road network is frozen by trigger
INSERT INTO public.road_network_nodes(osm_node_id, network_snapshot_id, latitude, longitude, component_id, active_flag)
VALUES (1000, 'OSM-OPS-TEST-SNAPSHOT', 3.0105, 101.0105, 1, true),
       (999,  'OSM-OPS-TEST-SNAPSHOT', 3.0200, 101.0200, 1, true);
INSERT INTO public.road_network_edges(source_node, target_node, road_km, travel_minutes)
SELECT n.osm_node_id, 1000, 1, 2.5 FROM public.road_network_nodes n WHERE n.osm_node_id NOT IN (999, 1000)
UNION ALL
SELECT 1000, n.osm_node_id, 1, 2.5 FROM public.road_network_nodes n WHERE n.osm_node_id NOT IN (999, 1000)
UNION ALL SELECT 1000, 999, 0.5, 1 UNION ALL SELECT 999, 1000, 0.5, 1;

-- The worker's path set for a matrix (all ordered pairs, star paths).
CREATE FUNCTION public.test_star_paths(p_matrix uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_agg(jsonb_build_array(a, b, jsonb_build_array(
           (SELECT edge_id FROM public.road_network_edges WHERE source_node=a::bigint AND target_node=1000),
           (SELECT edge_id FROM public.road_network_edges WHERE source_node=1000 AND target_node=b::bigint)))
         ORDER BY a, b)
    FROM routing_private.matrices m,
         jsonb_array_elements_text(m.body->'node_order') a,
         jsonb_array_elements_text(m.body->'node_order') b
   WHERE m.matrix_id = p_matrix AND a <> b
$$;
