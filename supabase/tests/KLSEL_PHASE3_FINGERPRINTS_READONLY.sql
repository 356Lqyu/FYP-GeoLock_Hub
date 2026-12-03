-- Phase 3 pre/post fingerprints for NEW KLSEL (ppwmdsyoesvhgmqiaoxa) ONLY. READ ONLY.
-- Run immediately before and immediately after the migration (and after any
-- rollback). Expected:
--   recovery_body: dc0fe3ef... before / after rollback, 638669c7... after Phase 3
--   every other row: IDENTICAL before and after (nothing else may change).
-- Bodies are hashed with CR removed (NEW KLSEL stores CRLF bodies).
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '15s';

WITH fn AS (
    SELECT p.oid, p.oid::regprocedure::text AS sig, n.nspname,
           md5(replace(coalesce(p.prosrc, ''), E'\r', '')) AS body,
           md5(concat_ws('|', pg_get_userbyid(p.proowner), p.prosecdef, p.provolatile,
                         array_to_string(p.proconfig, ','), p.proacl::text)) AS meta
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname IN ('public', 'routing_private', 'fleet_private', 'resolution_private')
), target AS (
    SELECT * FROM fn WHERE oid = to_regprocedure('public.get_my_historical_planning_recovery(uuid,uuid)')
), others AS (
    SELECT * FROM fn WHERE oid IS DISTINCT FROM to_regprocedure('public.get_my_historical_planning_recovery(uuid,uuid)')
), trig AS (
    SELECT t.tgrelid::regclass::text || '.' || t.tgname || '=' || t.tgenabled::text || ':' || t.tgfoid::regprocedure::text AS item
    FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE NOT t.tgisinternal AND n.nspname IN ('public', 'routing_private', 'fleet_private', 'resolution_private')
), tbl AS (
    SELECT c.oid::regclass::text || ':' || coalesce(c.relacl::text, '') || ':' || c.relrowsecurity::text AS item
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind IN ('r', 'p', 'v') AND n.nspname IN ('public', 'routing_private', 'fleet_private', 'resolution_private')
)
SELECT 'recovery_body' AS item, (SELECT left(body, 8) FROM target) AS fingerprint, NULL::bigint AS objects
UNION ALL SELECT 'recovery_meta (owner/secdef/volatility/config/acl)', (SELECT left(meta, 8) FROM target), NULL
UNION ALL SELECT 'other_function_bodies', left(md5(string_agg(sig || '=' || body, ';' ORDER BY sig)), 8), count(*) FROM others
UNION ALL SELECT 'other_function_meta', left(md5(string_agg(sig || '=' || meta, ';' ORDER BY sig)), 8), count(*) FROM others
UNION ALL SELECT 'key_functions: inner auth / Start Route / actor_lock / fence / horizon / attest / submit',
    left(md5(string_agg(sig || '=' || body || meta, ';' ORDER BY sig)), 8), count(*)
    FROM fn WHERE oid IN (to_regprocedure('public.authorize_my_routing_candidate(uuid,uuid,timestamptz)'),
                          to_regprocedure('public.authorize_and_start_my_route(uuid,uuid)'),
                          to_regprocedure('routing_private.actor_lock(uuid,boolean)'),
                          to_regprocedure('routing_private.fence_expired_routing_candidate()'),
                          to_regprocedure('routing_private.planning_horizon_end(timestamptz,jsonb)'),
                          to_regprocedure('public.attest_routing_candidate(uuid,text,jsonb)'),
                          to_regprocedure('public.submit_routing_candidate(uuid,uuid,jsonb)'))
UNION ALL SELECT 'triggers', left(md5(string_agg(item, ';' ORDER BY item)), 8), count(*) FROM trig
UNION ALL SELECT 'tables_acl_rls', left(md5(string_agg(item, ';' ORDER BY item)), 8), count(*) FROM tbl
ORDER BY item;

ROLLBACK;
