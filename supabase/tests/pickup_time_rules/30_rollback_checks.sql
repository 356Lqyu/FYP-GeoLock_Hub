\set ON_ERROR_STOP 1
DO $t$ BEGIN
 ASSERT (SELECT md5(prosrc) FROM pg_proc WHERE oid='routing_private.task_window(jsonb,timestamptz,jsonb)'::regprocedure)='82362da140f544be5d5ca5c622183fbb';
 ASSERT (SELECT md5(prosrc) FROM pg_proc WHERE oid='routing_private.observe_task(uuid)'::regprocedure)='53f058161125f26980f65303d45dccc1';
 ASSERT (SELECT md5(prosrc) FROM pg_proc WHERE oid='routing_private.task_digest(jsonb)'::regprocedure)='e28f2dba4773bbbe8e32a700047e6f6e';
 ASSERT to_regprocedure('routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric)') IS NULL;
 ASSERT to_regprocedure('routing_private.restrict_to_pickup_hours(jsonb,jsonb)') IS NULL;
 ASSERT (SELECT NOT body ? 'pickup_time_rule' AND (body-'policy_version')=(SELECT body-'policy_version' FROM routing_private.policies WHERE policy_id='e2b7532f-e3b9-4107-948e-f20f08355b04')
         AND digest=routing_private.hash(body) FROM routing_private.policies ORDER BY created_at DESC, policy_id LIMIT 1);
 ASSERT (SELECT count(*) FROM routing_private.policies)=4;
 RAISE NOTICE 'PASS R01 rollback restored the three deployed bodies, dropped both helpers, newest policy is v2-equivalent';
END $t$;
