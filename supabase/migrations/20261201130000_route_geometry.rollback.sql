-- Rollback for 20261201130000_route_geometry.sql. Removes only the objects it added;
-- stored display paths are discarded. Existing route, candidate and matrix data are untouched.
-- Roll back the routing worker first (or it will fail its runtime check when the RPC is gone).
BEGIN;
DROP FUNCTION IF EXISTS public.get_my_candidate_geometry(uuid);
DROP FUNCTION IF EXISTS public.get_my_route_geometry(uuid);
DROP FUNCTION IF EXISTS public.store_routing_matrix_paths(uuid,jsonb);
DROP FUNCTION IF EXISTS routing_private.geometry_status(jsonb,boolean);
DROP FUNCTION IF EXISTS routing_private.geometry_leg(uuid,text,text,boolean,text,integer,uuid,uuid);
DROP FUNCTION IF EXISTS routing_private.arc_path_check(integer[],text,text,text);
DROP TABLE IF EXISTS routing_private.matrix_arc_paths;
COMMIT;
