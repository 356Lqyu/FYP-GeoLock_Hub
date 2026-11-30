-- READ-ONLY preflight for 20261130110000_started_stop_source_check.sql on NEW KLSEL.
-- Writes nothing. Query 1: every row ok = true. Query 2: for each started, uncollected
-- stop: old_rule_fresh (current behaviour), dispatch_rows_untouched (every donation row
-- is still the version written by the dispatch transaction) and new_rule_fresh (the
-- migration's rule). new_rule_fresh is false where something genuinely changed after
-- dispatch; remaining_changes lists those parts.
BEGIN TRANSACTION READ ONLY;
SELECT check_name, ok FROM (VALUES
 ('project_remaining is the reviewed body', md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure),chr(13),''))='dd7acd39ccf76a08136b47f765813497'),
 ('task_digest is the reviewed body', md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.task_digest(jsonb)'::regprocedure),chr(13),''))='16a0b0534c403a4f68b9bbda300ea1c1'),
 ('observe_task is the reviewed body', md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.observe_task(uuid)'::regprocedure),chr(13),''))='78d757fadbf50b20823117ca862e89ad'),
 ('snapshot_task is the reviewed body', md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.snapshot_task(jsonb,uuid)'::regprocedure),chr(13),''))='61704ef635b841fe02fff0118a196aef'),
 ('helper not installed yet', to_regprocedure('routing_private.dispatched_observation(jsonb,jsonb)') IS NULL),
 ('project_remaining ACL is postgres only', (SELECT proacl::text FROM pg_proc WHERE oid='routing_private.project_remaining(uuid,timestamptz)'::regprocedure)='{postgres=X/postgres}'),
 ('items.dispatch_xid is xid8', (SELECT data_type FROM information_schema.columns WHERE table_schema='routing_private' AND table_name='items' AND column_name='dispatch_xid')='xid8'),
 ('dispatch_untouched not installed yet', to_regprocedure('routing_private.dispatch_untouched(jsonb,xid8)') IS NULL)
) c(check_name, ok);

WITH x AS (
 SELECT i.route_id, i.ordinal, i.dispatch_xid, i.observation_digest d0, routing_private.observe_task(i.task_id) o, routing_private.snapshot_task(sn.body,i.task_id) sn
 FROM routing_private.bindings b JOIN routing_private.candidates c USING (candidate_id) JOIN routing_private.snapshots sn USING (snapshot_id)
 JOIN routing_private.items i ON i.route_id=b.route_id
 WHERE b.closed_at IS NULL AND i.consumed_at IS NOT NULL AND i.collected_at IS NULL AND i.released_at IS NULL),
u AS (SELECT *, dispatch_xid IS NOT NULL AND jsonb_typeof(o->'donations')='array' AND jsonb_array_length(o->'donations')>0
   AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(o->'donations') z(v) LEFT JOIN public.donations d ON d.donation_id=(z.v->>'donation_id')::uuid
     WHERE d.donation_id IS NULL OR d.xmin::text IS DISTINCT FROM ((dispatch_xid::text::numeric % 4294967296)::bigint)::text) untouched FROM x),
n AS (SELECT *, CASE WHEN NOT untouched OR sn IS NULL OR o->'task'->>'task_status' IS DISTINCT FROM 'DISPATCHED' OR jsonb_typeof(o->'donations') IS DISTINCT FROM 'array' THEN o
   ELSE jsonb_set(o,'{donations}',(SELECT coalesce(jsonb_agg(CASE WHEN sd.v IS NOT NULL AND sd.v->>'donation_status'='CLAIMED' AND cd.v->>'donation_status'='PICKUP_IN_PROGRESS'
       THEN cd.v||jsonb_build_object('donation_status',sd.v->'donation_status','updated_at',sd.v->'updated_at') ELSE cd.v END ORDER BY cd.n),'[]'::jsonb)
     FROM jsonb_array_elements(o->'donations') WITH ORDINALITY cd(v,n)
     LEFT JOIN LATERAL (SELECT y.v FROM jsonb_array_elements(sn->'donations') y(v) WHERE y.v->>'donation_id'=cd.v->>'donation_id' LIMIT 1) sd ON true)) END nobs FROM u)
SELECT route_id, ordinal, o->'listing'->>'source_type' source_type,
       routing_private.task_digest(o)=d0 old_rule_fresh, untouched dispatch_rows_untouched,
       routing_private.task_digest(nobs)=d0 new_rule_fresh,
       (SELECT string_agg(k, ',' ORDER BY k) FROM unnest(array['task','claim','lease','listing','donations','batch','hub','inventory']) k
         WHERE ((nobs #- '{task,task_status}') #- '{hub,operating_hours}')->k IS DISTINCT FROM ((sn #- '{task,task_status}') #- '{hub,operating_hours}')->k) remaining_changes
FROM n ORDER BY route_id, ordinal;
COMMIT;
