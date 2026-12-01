-- Full rollback reopens the late-candidate gap. Disable recovery clients and
-- verify no prior retirement relies on this fence before using this rollback.
-- To roll back the app/API alone, revoke or drop only the public outcome RPC.
BEGIN;
SET LOCAL lock_timeout = '5s';
DROP FUNCTION public.get_my_historical_planning_recovery(uuid,uuid);
DROP TRIGGER fence_expired_routing_candidate ON routing_private.candidates;
DROP FUNCTION routing_private.fence_expired_routing_candidate();
DROP FUNCTION routing_private.planning_horizon_end(timestamptz,jsonb);
COMMIT;
