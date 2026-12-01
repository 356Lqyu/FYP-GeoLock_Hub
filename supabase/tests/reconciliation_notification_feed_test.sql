-- Run with shared_notification_feed_test.py on disposable PostgreSQL.
\ir shared_notification_feed_fixture.sql

INSERT INTO public.donation_categories(category_id, category_name)
VALUES (pg_temp.u(110), 'Rice');
UPDATE public.hub_batches SET batch_category_id = pg_temp.u(110) WHERE batch_id = pg_temp.u(31);
INSERT INTO public.donation_claims
  (claim_id, listing_id, ngo_user_id, request_id, claim_status, claimed_at)
VALUES (pg_temp.u(111), pg_temp.u(42), pg_temp.u(3), pg_temp.u(211), 'RECONCILIATION_REQUIRED', pg_temp.t(14));
INSERT INTO public.claim_reconciliation_cases
  (case_id, claim_id, listing_id, source_type, case_status, opened_at)
VALUES (pg_temp.u(112), pg_temp.u(111), pg_temp.u(42), 'HUB_BATCH', 'OPEN', pg_temp.t(8));
INSERT INTO public.claim_reconciliation_evidence
  (request_id, case_id, actor_user_id, handover_confirmed, submitted_at)
VALUES (pg_temp.u(113), pg_temp.u(112), pg_temp.u(3), false, pg_temp.t(6));

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.u(5)::text, true);
SELECT pg_temp.check_that(
  (SELECT event_type = 'HANDOVER_STATEMENT_RECEIVED' AND occurred_at = pg_temp.t(6)
      AND target_type = 'hubBatch' AND target_id = pg_temp.u(31)
    FROM public.get_my_notification_feed('HUB_ADMIN', pg_temp.u(11))
    WHERE event_id = 'statement:' || pg_temp.u(112) || ':1')
  AND NOT EXISTS (
    SELECT 1 FROM public.get_my_notification_feed('HUB_ADMIN', pg_temp.u(11))
    WHERE event_id = 'resolved:' || pg_temp.u(112)
  ), 'an open case did not show only its counterpart statement');

RESET ROLE;
-- A client refreshing the same feed sees the case's transition to its final state.
-- Two different claims in the same batch deliberately resolve at the same instant.
UPDATE public.donation_claims SET claim_status = 'RELEASED', closed_at = pg_temp.t(5),
  close_reason = 'RECONCILED_NO_HANDOVER' WHERE claim_id = pg_temp.u(111);
UPDATE public.claim_reconciliation_cases SET case_status = 'RESOLVED_RELEASED',
  resolved_at = pg_temp.t(5), resolution_reason = 'BOTH_PARTIES_CONFIRMED_NO_HANDOVER'
  WHERE case_id = pg_temp.u(112);
UPDATE public.donation_claims SET close_reason = 'RECONCILED_HANDOVER_CONFIRMED'
  WHERE claim_id = pg_temp.u(54);
UPDATE public.claim_reconciliation_cases SET resolution_reason = 'BOTH_PARTIES_CONFIRMED_HANDOVER'
  WHERE case_id = pg_temp.u(72);
UPDATE public.donation_claims SET close_reason = 'RECONCILED_STARTED_NO_HANDOVER'
  WHERE claim_id = pg_temp.u(52);
UPDATE public.claim_reconciliation_cases SET resolution_reason = 'BOTH_PARTIES_CONFIRMED_NO_HANDOVER',
  evidence_round = 2 WHERE case_id = pg_temp.u(71);
INSERT INTO public.claim_reconciliation_evidence
  (request_id, case_id, actor_user_id, handover_confirmed, submitted_at, evidence_round)
VALUES (pg_temp.u(114), pg_temp.u(71), pg_temp.u(1), false, pg_temp.t(11), 2),
       (pg_temp.u(115), pg_temp.u(71), pg_temp.u(3), false, pg_temp.t(11), 2),
       (pg_temp.u(116), pg_temp.u(112), pg_temp.u(5), false, pg_temp.t(5), 1);

-- Same claim ID but a separate case. The production unique constraint prevents
-- this shape today. The unconstrained fixture tests that suppression is case-bound.
INSERT INTO public.claim_reconciliation_cases
  (case_id, claim_id, listing_id, source_type, case_status, opened_at)
VALUES (pg_temp.u(117), pg_temp.u(111), pg_temp.u(42), 'HUB_BATCH', 'MANUAL_REVIEW', pg_temp.t(8));
INSERT INTO public.claim_reconciliation_evidence
  (request_id, case_id, actor_user_id, handover_confirmed, submitted_at)
VALUES (pg_temp.u(118), pg_temp.u(117), pg_temp.u(3), true, pg_temp.t(6)),
       (pg_temp.u(119), pg_temp.u(117), pg_temp.u(5), false, pg_temp.t(6));

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.u(5)::text, true);
WITH feed AS MATERIALIZED (SELECT * FROM public.get_my_notification_feed('HUB_ADMIN', pg_temp.u(11)))
SELECT pg_temp.check_that(
  (SELECT title = 'Handover resolved — not collected' AND
      message = 'The handover review for the Rice batch was resolved without collection.'
      AND target_type = 'hubBatch' AND target_id = pg_temp.u(31) AND NOT needs_action
    FROM feed WHERE event_id = 'resolved:' || pg_temp.u(112))
  AND (SELECT title = 'Handover resolved — collected' AND
      message = 'The handover review for the Rice batch confirmed collection.'
    FROM feed WHERE event_id = 'resolved:' || pg_temp.u(72))
  AND (SELECT count(*) = 2 FROM feed WHERE event_type = 'HANDOVER_RESOLVED'
    AND occurred_at = pg_temp.t(5))
  AND NOT EXISTS (SELECT 1 FROM feed WHERE event_id IN (
    'statement:' || pg_temp.u(112) || ':1', 'statement:' || pg_temp.u(72) || ':1',
    'CLOSED:' || pg_temp.u(111), 'CLOSED:' || pg_temp.u(54)))
  AND (SELECT count(*) = 5 FROM feed WHERE event_id IN (
    'statement:' || pg_temp.u(117) || ':1', 'CLOSED:' || pg_temp.u(55),
    'CASE:' || pg_temp.u(112), 'CLAIMED:' || pg_temp.u(111), 'PICKUP:' || pg_temp.u(54))),
  'Hub resolution, independent case, or historical milestones differ');

WITH RECURSIVE pages AS (
  SELECT 1 AS page, f.* FROM public.get_my_notification_feed('HUB_ADMIN', pg_temp.u(11), 1) f
  UNION ALL
  SELECT p.page + 1, f.* FROM pages p
  CROSS JOIN LATERAL public.get_my_notification_feed(
    'HUB_ADMIN', pg_temp.u(11), 1, p.occurred_at, p.event_id) f
  WHERE p.page < 100
), all_rows AS (
  SELECT * FROM public.get_my_notification_feed('HUB_ADMIN', pg_temp.u(11), 100)
)
SELECT pg_temp.check_that(
  (SELECT array_agg(event_id ORDER BY page) FROM pages) =
  (SELECT array_agg(event_id ORDER BY occurred_at DESC, event_id COLLATE "C") FROM all_rows),
  'single-item cursors lost, duplicated or resurrected an event');

WITH legacy AS (
  SELECT * FROM public.get_my_hub_activity(pg_temp.u(11), 200)
  WHERE event_key NOT IN ('CLOSED:' || pg_temp.u(111), 'CLOSED:' || pg_temp.u(54))
)
SELECT pg_temp.check_that(NOT EXISTS(
  SELECT 1 FROM legacy a LEFT JOIN public.get_my_notification_feed('HUB_ADMIN', pg_temp.u(11)) f
    ON f.event_id = a.event_key AND f.event_type = a.event_type AND f.occurred_at = a.occurred_at
    AND f.title = a.title AND f.message = a.message AND f.needs_action = a.needs_action
    AND f.target_id = coalesce(a.donation_id, a.batch_id)
    AND f.target_type = CASE WHEN a.donation_id IS NOT NULL THEN 'hubDonation' ELSE 'hubBatch' END
  WHERE f.event_id IS NULL
), 'an unrelated legacy Hub notification changed');

SELECT set_config('request.jwt.claim.sub', pg_temp.u(1)::text, true);
WITH feed AS MATERIALIZED (SELECT * FROM public.get_my_notification_feed('DONOR'))
SELECT pg_temp.check_that(
  (SELECT title = 'Handover resolved — not collected' AND
      message = 'The handover review for Donation 21 was resolved without collection.'
      AND target_type = 'donorReconciliation' AND target_id = pg_temp.u(21)
    FROM feed WHERE event_id = 'resolved:' || pg_temp.u(71))
  AND (SELECT count(*) = 4 FROM feed WHERE event_id IN (
    'statement:' || pg_temp.u(71) || ':1', 'expired:' || pg_temp.u(51) || ':' || pg_temp.u(21),
    'review:' || pg_temp.u(71), 'collected:' || pg_temp.u(54) || ':' || pg_temp.u(22)))
  AND NOT EXISTS (SELECT 1 FROM feed WHERE event_id IN (
    'statement:' || pg_temp.u(71) || ':2', 'released:' || pg_temp.u(52) || ':' || pg_temp.u(21),
    'resolved:' || pg_temp.u(72), 'resolved:' || pg_temp.u(112), 'review:' || pg_temp.u(73))),
  'Donor lost an earlier round or ordinary milestone, or received a foreign case');

SELECT set_config('request.jwt.claim.sub', pg_temp.u(3)::text, true);
WITH feed AS MATERIALIZED (SELECT * FROM public.get_my_notification_feed('NGO'))
SELECT pg_temp.check_that(
  (SELECT count(*) = 3 FROM feed WHERE event_type = 'HANDOVER_RESOLVED' AND target_type = 'ngoReconciliation')
  AND (SELECT count(*) = 4 FROM feed WHERE event_id IN (
    'statement:' || pg_temp.u(71) || ':1', 'statement:' || pg_temp.u(117) || ':1',
    'expired:' || pg_temp.u(55), 'pickup-started:' || pg_temp.u(54)))
  AND NOT EXISTS (SELECT 1 FROM feed WHERE event_id IN (
    'collected:' || pg_temp.u(54), 'released:' || pg_temp.u(111), 'released:' || pg_temp.u(52),
    'statement:' || pg_temp.u(71) || ':2', 'statement:' || pg_temp.u(72) || ':1',
    'statement:' || pg_temp.u(112) || ':1', 'review:' || pg_temp.u(73))),
  'NGO closure, separate cases, or scope differ');

SELECT set_config('request.jwt.claim.sub', pg_temp.u(4)::text, true);
SELECT pg_temp.check_that(
  (SELECT event_type = 'HANDOVER_STATEMENT_RECEIVED' FROM public.get_my_notification_feed('NGO')
    WHERE event_id = 'statement:' || pg_temp.u(73) || ':1')
  AND NOT EXISTS (SELECT 1 FROM public.get_my_notification_feed('NGO')
    WHERE event_type = 'HANDOVER_RESOLVED'), 'another NGO received a foreign resolution');

RESET ROLE;
-- An unrelated claim closure with the same timestamp remains visible even
-- when a recorded case says not collected. Ambiguous matching cases also keep the closure.
UPDATE public.donation_claims SET claim_status = 'RELEASED', closed_at = pg_temp.t(5),
  close_reason = 'NGO_CANCELLED' WHERE claim_id = pg_temp.u(55);
INSERT INTO public.claim_reconciliation_cases
  (case_id, claim_id, listing_id, source_type, case_status, opened_at, resolved_at, resolution_reason)
VALUES (pg_temp.u(120), pg_temp.u(55), pg_temp.u(42), 'HUB_BATCH', 'RESOLVED_RELEASED',
        pg_temp.t(12), pg_temp.t(5), 'BOTH_PARTIES_CONFIRMED_NO_HANDOVER'),
       (pg_temp.u(121), pg_temp.u(111), pg_temp.u(42), 'HUB_BATCH', 'RESOLVED_RELEASED',
        pg_temp.t(12), pg_temp.t(5), 'BOTH_PARTIES_CONFIRMED_NO_HANDOVER');
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', pg_temp.u(5)::text, true);
SELECT pg_temp.check_that(
  (SELECT count(*) = 2 FROM public.get_my_notification_feed('HUB_ADMIN', pg_temp.u(11))
    WHERE event_type = 'CLAIM_ENDED' AND event_id IN ('CLOSED:' || pg_temp.u(55), 'CLOSED:' || pg_temp.u(111))),
  'an unrelated or ambiguous closure was hidden');
SELECT set_config('request.jwt.claim.sub', pg_temp.u(3)::text, true);
SELECT pg_temp.check_that(
  (SELECT count(*) = 2 FROM public.get_my_notification_feed('NGO')
    WHERE event_type = 'CLAIM_RELEASED' AND event_id IN ('released:' || pg_temp.u(55), 'released:' || pg_temp.u(111))),
  'NGO lost an unrelated or ambiguous release');
SELECT set_config('request.jwt.claim.sub', pg_temp.u(1)::text, true);
SELECT pg_temp.check_that(
  (SELECT event_type = 'CLAIM_RELEASED' FROM public.get_my_notification_feed('DONOR')
    WHERE event_id = 'released:' || pg_temp.u(55) || ':' || pg_temp.u(22)),
  'Donor lost an unrelated release');
ROLLBACK;
\echo Reconciliation notification consolidation assertions passed.
