-- Run with shared_notification_feed_test.py in a disposable database.
\ir shared_notification_feed_fixture.sql

SELECT pg_temp.check_that(NOT has_function_privilege('anon',
  'public.get_my_notification_feed(text,uuid,integer,timestamptz,text)', 'EXECUTE')
  AND NOT has_function_privilege('service_role',
  'public.get_my_notification_feed(text,uuid,integer,timestamptz,text)', 'EXECUTE'), 'unexpected function grant');
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.u(1)::text, true);
SELECT pg_temp.check_that(
  (SELECT count(DISTINCT event_type)=10 AND count(*)=count(DISTINCT event_id)
    AND bool_and(to_jsonb(f)::text NOT LIKE '%Private %')
    FROM public.get_my_notification_feed('DONOR') f),
  'donor event matrix, duplicate or privacy failure');
SELECT pg_temp.check_that(
  (SELECT occurred_at=pg_temp.t(20) FROM public.get_my_notification_feed('DONOR')
    WHERE event_type='DONATION_RECEIVED')
  AND (SELECT count(*)=1 FROM public.get_my_notification_feed('DONOR') WHERE event_type='HANDOVER_STATEMENT_RECEIVED')
  AND NOT EXISTS(SELECT 1 FROM public.get_my_notification_feed('DONOR') WHERE target_id IN (pg_temp.u(23),pg_temp.u(24))),
  'donor timestamp, counterpart or ownership failure');
DO $test$
BEGIN
  BEGIN PERFORM public.get_my_notification_feed('NGO'); RAISE EXCEPTION 'cross-role access';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM public.get_my_notification_feed('DONOR', NULL, 2, statement_timestamp());
    RAISE EXCEPTION 'partial cursor accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
END;
$test$;
WITH first_page AS MATERIALIZED (SELECT * FROM public.get_my_notification_feed('DONOR',NULL,2)),
boundary AS (SELECT * FROM first_page ORDER BY occurred_at,event_id COLLATE "C" DESC LIMIT 1),
second_page AS (SELECT p.* FROM boundary c CROSS JOIN LATERAL
  public.get_my_notification_feed('DONOR',NULL,2,c.occurred_at,c.event_id) p),
actual AS (SELECT * FROM first_page UNION ALL SELECT * FROM second_page),
expected AS (SELECT * FROM public.get_my_notification_feed('DONOR',NULL,4))
SELECT pg_temp.check_that(
  (SELECT count(*)=4 AND count(DISTINCT event_id)=4 FROM actual)
  AND NOT EXISTS ((SELECT * FROM expected) EXCEPT (SELECT * FROM actual)), 'keyset paging lost or repeated a tied row');

SELECT set_config('request.jwt.claim.sub', pg_temp.u(3)::text, true);
SELECT pg_temp.check_that(
  (SELECT count(DISTINCT event_type)=12 AND count(*)=count(DISTINCT event_id)
    AND bool_and(to_jsonb(f)::text NOT LIKE '%Private %') FROM public.get_my_notification_feed('NGO') f),
  'NGO event matrix, duplicate or privacy failure');
SELECT pg_temp.check_that(
  (SELECT count(*)=2 FROM public.get_my_notification_feed('NGO')
    WHERE event_type='CLAIM_EXPIRED' AND occurred_at IN (pg_temp.t(13),pg_temp.t(16)))
  AND (SELECT occurred_at=pg_temp.t(11) FROM public.get_my_notification_feed('NGO') WHERE event_type='CLAIM_RELEASED')
  AND (SELECT target_id IS NULL FROM public.get_my_notification_feed('NGO')
    WHERE event_id='claimed:' || pg_temp.u(53))
  AND (SELECT occurred_at=pg_temp.t(7) AND target_type='route' AND target_id=pg_temp.u(91)
    FROM public.get_my_notification_feed('NGO') WHERE event_type='PICKUP_STARTED')
  AND NOT EXISTS(SELECT 1 FROM public.get_my_notification_feed('NGO')
    WHERE target_id IN (pg_temp.u(56),pg_temp.u(92),pg_temp.u(93),pg_temp.u(95))),
  'expiry versus release, blocked target, start time or route scope failure');
SELECT set_config('request.jwt.claim.sub', pg_temp.u(4)::text, true);
SELECT pg_temp.check_that(
  (SELECT needs_action FROM public.get_my_notification_feed('NGO') WHERE event_type='HANDOVER_REVIEW')
  AND (SELECT NOT needs_action AND occurred_at=pg_temp.t(9) FROM public.get_my_notification_feed('NGO')
    WHERE event_type='HANDOVER_STATEMENT_RECEIVED'),
  'account switching lost the open review or counterpart statement');

SELECT set_config('request.jwt.claim.sub', pg_temp.u(5)::text, true);
WITH legacy AS (SELECT * FROM public.get_my_hub_activity(pg_temp.u(11), 200)),
unmatched AS (
  SELECT a.event_key FROM legacy a LEFT JOIN public.get_my_notification_feed('HUB_ADMIN', pg_temp.u(11)) f
    ON f.event_id=a.event_key AND f.event_type=a.event_type AND f.occurred_at=a.occurred_at
    AND f.title=a.title AND f.message=a.message AND f.needs_action=a.needs_action
    AND f.target_id=coalesce(a.donation_id,a.batch_id)
    AND f.target_type=CASE WHEN a.donation_id IS NOT NULL THEN 'hubDonation' ELSE 'hubBatch' END
  WHERE f.event_id IS NULL
)
SELECT pg_temp.check_that((SELECT count(DISTINCT event_type)=10 FROM legacy)
  AND NOT EXISTS(SELECT 1 FROM unmatched)
  AND (SELECT count(DISTINCT event_type)=12 AND count(*)=count(DISTINCT event_id)
    FROM public.get_my_notification_feed('HUB_ADMIN', pg_temp.u(11))), 'Hub compatibility or deduplication failure');
DO $test$
BEGIN
  BEGIN PERFORM public.get_my_notification_feed('HUB_ADMIN', pg_temp.u(12));
    RAISE EXCEPTION 'foreign Hub access';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM set_config('request.jwt.claim.sub', pg_temp.u(7)::text, true);
  BEGIN PERFORM public.get_my_notification_feed('NGO'); RAISE EXCEPTION 'inactive NGO access';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM set_config('request.jwt.claim.sub', '', true);
  BEGIN PERFORM public.get_my_notification_feed('DONOR'); RAISE EXCEPTION 'missing JWT access';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END;
$test$;
ROLLBACK;
\echo Shared notification feed assertions passed.
