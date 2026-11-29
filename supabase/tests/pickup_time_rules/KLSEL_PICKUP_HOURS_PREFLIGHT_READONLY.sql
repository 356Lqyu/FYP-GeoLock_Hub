-- READ-ONLY preflight for 20261129100000_pickup_time_rules.sql and 20261129110000_routing_policy_guard.sql on NEW KLSEL (ppwmdsyoesvhgmqiaoxa).
-- Changes nothing. Every row must show ok = true before the migration is applied.
SELECT 'task_window body is the reviewed baseline' AS check,
       md5(replace(prosrc,chr(13),''))='82362da140f544be5d5ca5c622183fbb' AS ok
FROM pg_proc WHERE oid='routing_private.task_window(jsonb,timestamptz,jsonb)'::regprocedure
UNION ALL SELECT 'observe_task body is the reviewed baseline', md5(replace(prosrc,chr(13),''))='53f058161125f26980f65303d45dccc1'
FROM pg_proc WHERE oid='routing_private.observe_task(uuid)'::regprocedure
UNION ALL SELECT 'task_digest body is the reviewed baseline', md5(replace(prosrc,chr(13),''))='e28f2dba4773bbbe8e32a700047e6f6e'
FROM pg_proc WHERE oid='routing_private.task_digest(jsonb)'::regprocedure
UNION ALL SELECT 'begin_my_routing_snapshot body is the reviewed baseline (policy guard)', md5(replace(prosrc,chr(13),''))='cf8f19836bd466eb657de0eeca029557'
FROM pg_proc WHERE oid='public.begin_my_routing_snapshot(uuid,uuid,uuid[])'::regprocedure
UNION ALL SELECT 'helpers not present yet',
       to_regprocedure('routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric)') IS NULL
   AND to_regprocedure('routing_private.restrict_to_pickup_hours(jsonb,jsonb)') IS NULL
UNION ALL SELECT 'newest policy is v2 e2b7532f', (SELECT policy_id::text FROM routing_private.policies ORDER BY created_at DESC, policy_id LIMIT 1)='e2b7532f-e3b9-4107-948e-f20f08355b04'
UNION ALL SELECT 'v2 digest unchanged', EXISTS(SELECT 1 FROM routing_private.policies WHERE policy_id='e2b7532f-e3b9-4107-948e-f20f08355b04'
       AND digest='042003b70b7d355fac866b8426d4214e74115473e1730724ac6f9a20d6bab73e')
UNION ALL SELECT 'no policy has pickup_time_rule', NOT EXISTS(SELECT 1 FROM routing_private.policies WHERE body ? 'pickup_time_rule')
UNION ALL SELECT 'geolock_valid_operating_hours exists', to_regprocedure('public.geolock_valid_operating_hours(jsonb)') IS NOT NULL
UNION ALL SELECT 'active hubs with invalid/missing hours (informational; these hubs get NO pickup window under v3): '||
       (SELECT count(*) FROM public.community_hubs WHERE active_flag AND NOT public.geolock_valid_operating_hours(operating_hours)), true;
