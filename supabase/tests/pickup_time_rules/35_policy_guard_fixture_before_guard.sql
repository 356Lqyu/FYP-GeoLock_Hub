-- LOCAL disposable DB only. Creates an NGO and, BEFORE the guard is installed, a snapshot
-- request that selects policy v2 (allowed at that point). 40_policy_guard_tests.sql then
-- proves that this existing request still replays after the guard.
\set ON_ERROR_STOP 1
SET session_replication_role = replica;
INSERT INTO public.road_network_nodes(osm_node_id,network_snapshot_id,latitude,longitude,component_id,active_flag)
SELECT 990001,network_snapshot_id,3.1,101.6,1,true FROM public.road_network_coverage WHERE active_flag AND dataset_kind='OPERATIONAL' LIMIT 1;
INSERT INTO auth.users(id,email) VALUES('99999999-0000-4000-8000-000000000001','guard-ngo@local.test');
INSERT INTO public.user_profiles(user_id,full_name,role) VALUES('99999999-0000-4000-8000-000000000001','Guard NGO','NGO');
INSERT INTO public.ngo_profiles(user_id,role,ngo_name,operating_address,latitude,longitude,road_node_id,active_flag,location_verified_at,location_generation)
VALUES('99999999-0000-4000-8000-000000000001','NGO','Guard NGO','LOCAL',3.1,101.6,'990001',true,now()-interval '1 day',1);
SET session_replication_role = origin;
SET request.jwt.claim.sub = '99999999-0000-4000-8000-000000000001';
SET request.jwt.claim.role = 'authenticated';
CREATE TABLE public.pt_guard_evidence AS
SELECT (public.begin_my_routing_snapshot('99999999-0000-4000-8000-0000000000a2','e2b7532f-e3b9-4107-948e-f20f08355b04',NULL)->>'snapshot_id')::uuid AS pre_guard_v2_snapshot;
