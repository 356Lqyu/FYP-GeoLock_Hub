-- GeoLock Hub: post-completion handover acknowledgement (simplified Task B).
-- LOCAL IMPLEMENTATION ONLY - not deployed. Approved design: 24-hour counterpart window,
-- separate 24-hour NGO dispute-response window.
--
-- * The NGO completes pickups exactly as before: complete_pickup, claim, lease, task,
--   donation, listing, hub inventory, batch, route progression and the depot checkpoint are
--   untouched. A confirmation request is DERIVED from the existing COMPLETE_PICKUP record;
--   nothing is written in the route path.
-- * The donor (Direct Household Pickup) or hub admin (each Community Hub batch) answers once:
--   YES  -> HANDED_OVER statement -> status CONFIRMED;
--   NO   -> NOT_HANDED_OVER statement + reason -> status DISPUTED, NGO notified.
-- * The NGO may respond once to a dispute within 24 hours (collected / not collected).
--   Neither the dispute nor the response changes any stock or custody record.
-- * No answer within 24 hours -> UNACKNOWLEDGED (never shown as confirmed).
-- * Pickups completed before activation -> NOT_REQUESTED; completed by mutual reconciliation
--   (lease expiry or Task A path) -> RECONCILED_CONFIRMED. History is unchanged.
-- * Statements are immutable (trigger) and audited (audit_events). Idempotent per request.
-- * Notification wording no longer calls an NGO report "confirmed".
-- Not in scope: stock reversal, replacement donations, inventory ledgers, operator
-- escalation, batch withdrawal.
-- Rollback: 20261202110000_handover_acknowledgement.rollback.sql
BEGIN;

DO $guard$
DECLARE f record;
BEGIN
  IF to_regclass('public.handover_acknowledgements') IS NOT NULL
  OR to_regnamespace('handover_private') IS NOT NULL
  OR to_regprocedure('public.acknowledge_my_handover(uuid,boolean,text,uuid)') IS NOT NULL THEN
    RAISE EXCEPTION 'HANDOVER_ACK_ALREADY_APPLIED';
  END IF;
  -- Reviewed NEW KLSEL bodies (CR removed). The first two are replaced below; the rest must
  -- be exactly the reviewed versions because this design depends on their behaviour
  -- (completion audit, close_reason of reconciled collections, receipts). Task A does not
  -- change any of them, so the two migrations apply in either order.
  FOR f IN SELECT * FROM (VALUES
    ('public.get_my_notification_feed(text,uuid,integer,timestamp with time zone,text)','f02a8a503e706741c184a8bc50e98474'),
    ('public.get_my_hub_activity(uuid,integer)','75916be4383c1f062207f92c2e13ba3e'),
    ('public.complete_pickup(uuid,boolean)','26f0cd8cebe783c65b45e05649693860'),
    ('routing_private.legacy_complete_pickup(uuid,boolean)','ae1b885377292281da17951cb18afd55'),
    ('routing_private.coord_decide(uuid,uuid)','69fcdab19e8d9bcac672e6456cf534ff'),
    ('resolution_private.receipt(text,uuid,text,jsonb)','93cc5a0866ca81b66513e7986a7c1a29'),
    ('resolution_private.save_receipt(text,uuid,text,jsonb,jsonb)','de64d3d69fe99d9d3c1a073ac5a01711')) v(fn, h) LOOP
    IF to_regprocedure(f.fn) IS NULL
    OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid=to_regprocedure(f.fn)),chr(13),'')) <> f.h THEN
      RAISE EXCEPTION 'HANDOVER_ACK_UNEXPECTED_BASE: % differs from the reviewed version', f.fn;
    END IF;
  END LOOP;
END $guard$;

-- ---------------------------------------------------------------------------------------------
-- 1. Configuration: activation time and the two 24-hour windows.
-- ---------------------------------------------------------------------------------------------
CREATE SCHEMA handover_private;
REVOKE ALL ON SCHEMA handover_private FROM PUBLIC;

CREATE TABLE handover_private.config (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  activated_at timestamptz NOT NULL,
  ack_window interval NOT NULL DEFAULT interval '24 hours' CHECK (ack_window > interval '0'),
  response_window interval NOT NULL DEFAULT interval '24 hours' CHECK (response_window > interval '0')
);
-- Only pickups completed after this migration are asked for confirmation; older completed
-- pickups stay NOT_REQUESTED (history is preserved and never re-labelled).
INSERT INTO handover_private.config(activated_at) VALUES (statement_timestamp());

-- ---------------------------------------------------------------------------------------------
-- 2. Immutable acknowledgement evidence: one counterpart statement per completed claim, ever,
--    plus at most one NGO response to a dispute. Never touches custody rows.
-- ---------------------------------------------------------------------------------------------
CREATE TABLE public.handover_acknowledgements (
  claim_id uuid PRIMARY KEY REFERENCES public.donation_claims(claim_id),
  listing_id uuid NOT NULL REFERENCES public.listings(listing_id),
  source_type text NOT NULL,
  donation_id uuid,
  batch_id uuid,
  hub_id uuid,
  actor_user_id uuid NOT NULL,
  actor_role text NOT NULL,
  handed_over boolean NOT NULL,
  reason text,
  request_id uuid NOT NULL UNIQUE,
  submitted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  ngo_user_id uuid,
  ngo_collected boolean,
  ngo_note text,
  ngo_request_id uuid UNIQUE,
  ngo_responded_at timestamptz,
  CONSTRAINT handover_ack_source_check CHECK (
    (source_type = 'DIRECT_DONATION' AND donation_id IS NOT NULL AND batch_id IS NULL AND hub_id IS NULL AND actor_role = 'DONOR')
    OR (source_type = 'HUB_BATCH' AND batch_id IS NOT NULL AND donation_id IS NULL AND hub_id IS NOT NULL AND actor_role = 'HUB_ADMIN')),
  CONSTRAINT handover_ack_reason_check CHECK (
    (handed_over AND reason IS NULL)
    OR (NOT handed_over AND reason IN ('NGO_DID_NOT_ARRIVE','ITEMS_STILL_HERE','PARTIAL_HANDOVER','OTHER'))),
  CONSTRAINT handover_ack_response_check CHECK (
    (ngo_user_id IS NULL AND ngo_collected IS NULL AND ngo_note IS NULL AND ngo_request_id IS NULL AND ngo_responded_at IS NULL)
    OR (NOT handed_over AND ngo_user_id IS NOT NULL AND ngo_collected IS NOT NULL AND ngo_request_id IS NOT NULL
        AND ngo_responded_at IS NOT NULL AND (ngo_note IS NULL OR char_length(ngo_note) BETWEEN 1 AND 280)))
);
ALTER TABLE public.handover_acknowledgements ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.handover_acknowledgements FROM PUBLIC;
DO $g$ DECLARE r text; BEGIN
  FOREACH r IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON TABLE public.handover_acknowledgements FROM %I', r);
    END IF;
  END LOOP;
END $g$;

-- Evidence is immutable. The only permitted UPDATE fills the NGO response columns once,
-- from all-NULL to all-set, on a dispute. DELETE is never allowed.
CREATE FUNCTION handover_private.guard_acknowledgement() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
DECLARE keep text[] := ARRAY['ngo_user_id','ngo_collected','ngo_note','ngo_request_id','ngo_responded_at'];
BEGIN
  IF TG_OP IN ('DELETE','TRUNCATE') THEN RAISE EXCEPTION 'HANDOVER_ACK_IMMUTABLE'; END IF;
  IF (to_jsonb(OLD) - keep) IS DISTINCT FROM (to_jsonb(NEW) - keep)
     OR OLD.ngo_request_id IS NOT NULL OR NEW.ngo_request_id IS NULL THEN
    RAISE EXCEPTION 'HANDOVER_ACK_IMMUTABLE';
  END IF;
  RETURN NEW;
END $function$;
CREATE TRIGGER handover_acknowledgement_immutable
  BEFORE UPDATE OR DELETE ON public.handover_acknowledgements
  FOR EACH ROW EXECUTE FUNCTION handover_private.guard_acknowledgement();
CREATE TRIGGER handover_acknowledgement_no_truncate
  BEFORE TRUNCATE ON public.handover_acknowledgements
  FOR EACH STATEMENT EXECUTE FUNCTION handover_private.guard_acknowledgement();

-- ---------------------------------------------------------------------------------------------
-- 3. Derived acknowledgement state of every COMPLETED claim (computed on read; no job).
--    Custody is read, never written.
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION handover_private.subjects()
RETURNS TABLE(
  claim_id uuid, listing_id uuid, source_type text, donation_id uuid, batch_id uuid, hub_id uuid,
  ngo_user_id uuid, ngo_name text, counterpart_user_id uuid, counterpart_role text,
  subject_title text, reference text, completed_at timestamptz, deadline timestamptz,
  status text, dispute_state text, handed_over boolean, reason text, acknowledged_at timestamptz,
  response_deadline timestamptz, ngo_collected boolean, ngo_note text, ngo_responded_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $function$
  SELECT c.claim_id, c.listing_id, l.source_type, l.donation_id, l.batch_id, b.hub_id,
    c.ngo_user_id, coalesce(n.ngo_name, 'The NGO'),
    CASE l.source_type WHEN 'DIRECT_DONATION' THEN d.donor_user_id ELSE h.admin_user_id END,
    CASE l.source_type WHEN 'DIRECT_DONATION' THEN 'DONOR' ELSE 'HUB_ADMIN' END,
    CASE l.source_type WHEN 'DIRECT_DONATION' THEN coalesce(d.title, 'Donation')
      ELSE coalesce(cat.category_name || ' batch', 'Hub batch') END,
    CASE l.source_type WHEN 'DIRECT_DONATION'
      THEN 'DN-' || upper(left(replace(l.donation_id::text, '-', ''), 8))
      ELSE 'HB-' || upper(left(replace(l.batch_id::text, '-', ''), 8)) END,
    c.closed_at, c.closed_at + cfg.ack_window,
    CASE WHEN a.claim_id IS NOT NULL AND a.handed_over THEN 'CONFIRMED'
      WHEN a.claim_id IS NOT NULL THEN 'DISPUTED'
      WHEN c.close_reason = 'RECONCILED_HANDOVER_CONFIRMED' THEN 'RECONCILED_CONFIRMED'
      WHEN NOT req.requested THEN 'NOT_REQUESTED'
      WHEN statement_timestamp() < c.closed_at + cfg.ack_window THEN 'AWAITING_CONFIRMATION'
      ELSE 'UNACKNOWLEDGED' END,
    CASE WHEN a.claim_id IS NULL OR a.handed_over THEN NULL
      WHEN a.ngo_collected THEN 'NGO_MAINTAINS'
      WHEN a.ngo_collected = false THEN 'NGO_WITHDREW'
      WHEN statement_timestamp() < a.submitted_at + cfg.response_window THEN 'AWAITING_NGO'
      ELSE 'NGO_NO_RESPONSE' END,
    a.handed_over, a.reason, a.submitted_at,
    CASE WHEN a.claim_id IS NOT NULL AND NOT a.handed_over THEN a.submitted_at + cfg.response_window END,
    a.ngo_collected, a.ngo_note, a.ngo_responded_at
  FROM public.donation_claims c
  JOIN public.listings l ON l.listing_id = c.listing_id
  CROSS JOIN handover_private.config cfg
  LEFT JOIN public.donations d ON d.donation_id = l.donation_id
  LEFT JOIN public.hub_batches b ON b.batch_id = l.batch_id
  LEFT JOIN public.community_hubs h ON h.hub_id = b.hub_id
  LEFT JOIN public.donation_categories cat ON cat.category_id = b.batch_category_id
  LEFT JOIN public.ngo_profiles n ON n.user_id = c.ngo_user_id
  LEFT JOIN public.handover_acknowledgements a ON a.claim_id = c.claim_id
  CROSS JOIN LATERAL (
    SELECT c.close_reason IS NULL AND c.closed_at IS NOT NULL AND c.closed_at >= cfg.activated_at
      AND EXISTS (SELECT 1 FROM public.audit_events e WHERE e.claim_id = c.claim_id
                  AND e.event_type = 'COMPLETE_PICKUP' AND e.outcome = 'SUCCESS') AS requested
  ) req
  WHERE c.claim_status = 'COMPLETED'
$function$;

CREATE FUNCTION handover_private.reason_label(p_reason text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $function$
  SELECT CASE p_reason WHEN 'NGO_DID_NOT_ARRIVE' THEN 'NGO did not arrive'
    WHEN 'ITEMS_STILL_HERE' THEN 'items are still here'
    WHEN 'PARTIAL_HANDOVER' THEN 'only part was handed over'
    WHEN 'OTHER' THEN 'other reason' END
$function$;

CREATE FUNCTION handover_private.myt(p_at timestamptz) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $function$
  SELECT to_char(p_at AT TIME ZONE 'Asia/Kuala_Lumpur', 'DD Mon HH24:MI')
$function$;

-- ---------------------------------------------------------------------------------------------
-- 4. Counterpart statement: donor (direct household pickup) or hub admin (each hub batch).
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION public.acknowledge_my_handover(p_claim uuid, p_handed_over boolean, p_reason text, p_request uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
  uid uuid := auth.uid();
  actor text := 'user:' || auth.uid();
  payload jsonb := jsonb_build_object('claim', p_claim, 'handed_over', p_handed_over, 'reason', p_reason);
  prior jsonb; result jsonb; s record; v_at timestamptz;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF p_claim IS NULL OR p_handed_over IS NULL OR p_request IS NULL THEN
    RAISE EXCEPTION 'CLAIM_ANSWER_AND_REQUEST_REQUIRED';
  END IF;
  prior := resolution_private.receipt(actor, p_request, 'HANDOVER_ACKNOWLEDGEMENT', payload);
  IF prior IS NOT NULL THEN RETURN prior; END IF;
  IF (p_handed_over AND p_reason IS NOT NULL) OR (NOT p_handed_over AND (p_reason IS NULL OR
      p_reason NOT IN ('NGO_DID_NOT_ARRIVE','ITEMS_STILL_HERE','PARTIAL_HANDOVER','OTHER'))) THEN
    RAISE EXCEPTION 'HANDOVER_ACK_REASON_INVALID';
  END IF;
  -- Serialises statements for this claim only. No claim, lease, custody or route row is
  -- locked or written, so route operations are never blocked.
  PERFORM pg_advisory_xact_lock(hashtextextended('handover-ack:' || p_claim::text, 0));
  SELECT * INTO s FROM handover_private.subjects() x WHERE x.claim_id = p_claim;
  IF s.claim_id IS NULL OR s.counterpart_user_id IS DISTINCT FROM uid OR NOT EXISTS (
       SELECT 1 FROM public.user_profiles u WHERE u.user_id = uid AND u.role = s.counterpart_role) THEN
    RAISE EXCEPTION 'HANDOVER_ACK_FORBIDDEN';
  END IF;
  IF s.status IN ('CONFIRMED','DISPUTED') THEN RAISE EXCEPTION 'HANDOVER_ACK_ALREADY_RECORDED'; END IF;
  IF s.status IN ('NOT_REQUESTED','RECONCILED_CONFIRMED') THEN RAISE EXCEPTION 'HANDOVER_ACK_NOT_REQUESTED'; END IF;
  IF s.status <> 'AWAITING_CONFIRMATION' OR clock_timestamp() >= s.deadline THEN
    RAISE EXCEPTION 'HANDOVER_ACK_WINDOW_CLOSED';
  END IF;

  INSERT INTO public.handover_acknowledgements(claim_id, listing_id, source_type, donation_id, batch_id, hub_id,
    actor_user_id, actor_role, handed_over, reason, request_id)
  VALUES (p_claim, s.listing_id, s.source_type, s.donation_id, s.batch_id,
    CASE WHEN s.source_type = 'HUB_BATCH' THEN s.hub_id END,
    uid, s.counterpart_role, p_handed_over, p_reason, p_request)
  RETURNING submitted_at INTO v_at;
  INSERT INTO public.audit_events(actor_user_id, actor_role, entity_type, entity_id, event_type, request_id,
    claim_id, reason_code, outcome, details)
  VALUES (uid, s.counterpart_role, 'CLAIM', p_claim,
    CASE WHEN p_handed_over THEN 'HANDOVER_ACKNOWLEDGED' ELSE 'HANDOVER_DISPUTED' END,
    p_request, p_claim, p_reason, 'SUCCESS',
    jsonb_build_object('handed_over', p_handed_over, 'source_type', s.source_type,
      'donation_id', s.donation_id, 'batch_id', s.batch_id, 'reference', s.reference,
      'completed_at', s.completed_at, 'deadline', s.deadline, 'custody_changed', false));
  result := jsonb_build_object('contract', 'geolock.handover-acknowledgement.v1',
    'outcome', CASE WHEN p_handed_over THEN 'CONFIRMED' ELSE 'DISPUTED' END,
    'claim_id', p_claim, 'reference', s.reference, 'handed_over', p_handed_over, 'reason', p_reason,
    'acknowledged_at', v_at, 'custody_changed', false);
  RETURN resolution_private.save_receipt(actor, p_request, 'HANDOVER_ACKNOWLEDGEMENT', payload, result);
END $function$;

-- ---------------------------------------------------------------------------------------------
-- 5. The NGO's single response to a dispute, within 24 hours of the dispute.
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION public.respond_to_my_handover_dispute(p_claim uuid, p_collected boolean, p_note text, p_request uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
  uid uuid := auth.uid();
  actor text := 'user:' || auth.uid();
  note text := nullif(btrim(p_note), '');
  payload jsonb := jsonb_build_object('claim', p_claim, 'collected', p_collected, 'note', nullif(btrim(p_note), ''));
  prior jsonb; result jsonb; s record; v_at timestamptz := clock_timestamp();
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF p_claim IS NULL OR p_collected IS NULL OR p_request IS NULL THEN
    RAISE EXCEPTION 'CLAIM_ANSWER_AND_REQUEST_REQUIRED';
  END IF;
  prior := resolution_private.receipt(actor, p_request, 'HANDOVER_DISPUTE_RESPONSE', payload);
  IF prior IS NOT NULL THEN RETURN prior; END IF;
  IF char_length(note) > 280 THEN RAISE EXCEPTION 'HANDOVER_NOTE_TOO_LONG'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('handover-ack:' || p_claim::text, 0));
  SELECT * INTO s FROM handover_private.subjects() x WHERE x.claim_id = p_claim;
  IF s.claim_id IS NULL OR s.ngo_user_id IS DISTINCT FROM uid OR NOT EXISTS (
       SELECT 1 FROM public.user_profiles u WHERE u.user_id = uid AND u.role = 'NGO') THEN
    RAISE EXCEPTION 'HANDOVER_DISPUTE_FORBIDDEN';
  END IF;
  IF s.status <> 'DISPUTED' THEN RAISE EXCEPTION 'HANDOVER_DISPUTE_NOT_FOUND'; END IF;
  IF s.dispute_state IN ('NGO_MAINTAINS','NGO_WITHDREW') THEN RAISE EXCEPTION 'HANDOVER_DISPUTE_ALREADY_ANSWERED'; END IF;
  IF s.dispute_state <> 'AWAITING_NGO' OR v_at >= s.response_deadline THEN
    RAISE EXCEPTION 'HANDOVER_DISPUTE_WINDOW_CLOSED';
  END IF;
  UPDATE public.handover_acknowledgements
     SET ngo_user_id = uid, ngo_collected = p_collected, ngo_note = note,
         ngo_request_id = p_request, ngo_responded_at = v_at
   WHERE handover_acknowledgements.claim_id = p_claim;
  INSERT INTO public.audit_events(actor_user_id, actor_role, entity_type, entity_id, event_type, request_id,
    claim_id, outcome, details)
  VALUES (uid, 'NGO', 'CLAIM', p_claim, 'HANDOVER_DISPUTE_RESPONSE', p_request, p_claim, 'SUCCESS',
    jsonb_build_object('ngo_collected', p_collected, 'reference', s.reference, 'custody_changed', false));
  result := jsonb_build_object('contract', 'geolock.handover-dispute-response.v1',
    'outcome', CASE WHEN p_collected THEN 'NGO_MAINTAINS' ELSE 'NGO_WITHDREW' END,
    'claim_id', p_claim, 'reference', s.reference, 'ngo_collected', p_collected,
    'responded_at', v_at, 'custody_changed', false);
  RETURN resolution_private.save_receipt(actor, p_request, 'HANDOVER_DISPUTE_RESPONSE', payload, result);
END $function$;

-- ---------------------------------------------------------------------------------------------
-- 6. Read: the caller's acknowledgements. No address, coordinate or phone is returned.
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION public.get_my_handover_acknowledgements(p_role text, p_hub uuid DEFAULT NULL, p_subject uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $function$
DECLARE uid uuid := auth.uid();
BEGIN
  IF uid IS NULL OR p_role IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_profiles u WHERE u.user_id = uid AND u.role = p_role
  ) OR NOT (CASE p_role
    WHEN 'DONOR' THEN p_hub IS NULL
    WHEN 'NGO' THEN p_hub IS NULL AND EXISTS (
      SELECT 1 FROM public.ngo_profiles n WHERE n.user_id = uid AND n.active_flag)
    WHEN 'HUB_ADMIN' THEN EXISTS (
      SELECT 1 FROM public.community_hubs h WHERE h.hub_id = p_hub AND h.admin_user_id = uid)
    ELSE false END)
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'HANDOVER_ACK_SCOPE_FORBIDDEN';
  END IF;
  RETURN jsonb_build_object('contract', 'geolock.handover-acknowledgements.v1', 'rows', coalesce((
    SELECT jsonb_agg(jsonb_build_object(
      'claim_id', s.claim_id, 'source_type', s.source_type, 'donation_id', s.donation_id,
      'batch_id', s.batch_id, 'reference', s.reference, 'title', s.subject_title,
      'ngo_name', s.ngo_name, 'counterpart_role', s.counterpart_role,
      'completed_at', s.completed_at, 'deadline', s.deadline, 'status', s.status,
      'dispute_state', s.dispute_state, 'handed_over', s.handed_over, 'reason', s.reason,
      'acknowledged_at', s.acknowledged_at, 'response_deadline', s.response_deadline,
      'ngo_collected', s.ngo_collected, 'ngo_note', s.ngo_note, 'ngo_responded_at', s.ngo_responded_at,
      'can_acknowledge', p_role <> 'NGO' AND s.status = 'AWAITING_CONFIRMATION',
      'can_respond', p_role = 'NGO' AND s.dispute_state = 'AWAITING_NGO')
      ORDER BY s.completed_at DESC, s.claim_id)
    FROM (SELECT * FROM handover_private.subjects() x
          WHERE CASE p_role
            WHEN 'DONOR' THEN x.counterpart_role = 'DONOR' AND x.counterpart_user_id = uid
            WHEN 'NGO' THEN x.ngo_user_id = uid
            ELSE x.counterpart_role = 'HUB_ADMIN' AND x.hub_id = p_hub AND x.counterpart_user_id = uid END
            AND (p_subject IS NULL OR p_subject IN (x.claim_id, x.donation_id, x.batch_id))
            AND (p_subject IS NOT NULL OR x.status <> 'NOT_REQUESTED')
          ORDER BY x.completed_at DESC, x.claim_id LIMIT 100) s), '[]'::jsonb));
END $function$;

-- 7. Notification feed (DONOR, NGO) and hub activity (HUB_ADMIN).
CREATE OR REPLACE FUNCTION public.get_my_notification_feed(p_role text, p_hub uuid DEFAULT NULL::uuid, p_limit integer DEFAULT 50, p_before_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_before_id text DEFAULT NULL::text)
 RETURNS TABLE(event_id text, event_type text, occurred_at timestamp with time zone, title text, message text, target_type text, target_id uuid, needs_action boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  actor uuid := auth.uid();
BEGIN
  IF actor IS NULL OR p_role IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_profiles u WHERE u.user_id = actor AND u.role = p_role
  ) OR NOT (CASE p_role
    WHEN 'DONOR' THEN p_hub IS NULL AND EXISTS (
      SELECT 1 FROM public.donor_profiles d WHERE d.user_id = actor)
    WHEN 'NGO' THEN p_hub IS NULL AND EXISTS (
      SELECT 1 FROM public.ngo_profiles n WHERE n.user_id = actor AND n.active_flag)
    WHEN 'HUB_ADMIN' THEN EXISTS (
      SELECT 1 FROM public.community_hubs h WHERE h.hub_id = p_hub AND h.admin_user_id = actor)
    ELSE false END)
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'NOTIFICATION_SCOPE_FORBIDDEN';
  END IF;
  IF (p_before_at IS NULL) <> (p_before_id IS NULL)
    OR (p_before_id IS NOT NULL AND (length(p_before_id) NOT BETWEEN 1 AND 160))
    OR (p_before_at IS NOT NULL AND NOT isfinite(p_before_at))
  THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'INVALID_NOTIFICATION_CURSOR';
  END IF;

  RETURN QUERY
  WITH donations AS MATERIALIZED (
    SELECT d.donation_id, d.created_at
    FROM public.donations d
    WHERE p_role = 'DONOR' AND d.donor_user_id = actor
  ), reservations AS MATERIALIZED (
    SELECT r.reservation_id, r.donation_id, r.hub_id, r.reserved_at,
      row_number() OVER (PARTITION BY r.donation_id
        ORDER BY r.reserved_at DESC, r.reservation_id DESC) = 1 AS latest
    FROM donations d JOIN public.hub_reservations r USING (donation_id)
  ), donor_listings AS (
    SELECT l.listing_id, d.donation_id, NULL::timestamptz AS added_at
    FROM donations d JOIN public.listings l ON l.donation_id = d.donation_id
    WHERE l.source_type = 'DIRECT_DONATION'
    UNION ALL
    SELECT l.listing_id, d.donation_id, m.added_at
    FROM donations d JOIN public.hub_batch_members m USING (donation_id)
    JOIN public.hub_batches b ON b.batch_id = m.batch_id AND b.hub_id = m.hub_id
    JOIN public.listings l ON l.batch_id = b.batch_id AND l.source_type = 'HUB_BATCH'
    WHERE m.membership_status = 'ACTIVE' AND b.published_at IS NOT NULL
  ), claims AS MATERIALIZED (
    SELECT c.*, l.source_type, l.donation_id AS direct_donation, l.batch_id,
      s.donation_id AS donor_target, source_actor.user_id AS counterpart,
      CASE WHEN l.source_type = 'DIRECT_DONATION'
        THEN coalesce(nullif(btrim(d.title), ''), 'the donation')
        WHEN cat.category_name IS NOT NULL THEN 'the ' || cat.category_name || ' batch'
        ELSE 'the batch' END AS subject_label,
      s.target_type, s.target_id
    FROM (
      SELECT c0.claim_id, dl.donation_id, 'donation'::text AS target_type, dl.donation_id AS target_id
      FROM donor_listings dl JOIN public.donation_claims c0 USING (listing_id)
      WHERE dl.added_at IS NULL OR dl.added_at <= c0.claimed_at
      UNION ALL
      SELECT c0.claim_id, NULL::uuid,
        CASE WHEN c0.claim_status <> 'ACTIVE' OR EXISTS (
          SELECT 1 FROM public.claim_leases le WHERE le.claim_id = c0.claim_id
          AND (le.lease_status = 'EXPIRED' OR
            (le.lease_status = 'ACTIVE' AND le.expires_at > statement_timestamp()))
        ) THEN 'claim' END, c0.claim_id
      FROM public.donation_claims c0
      WHERE p_role = 'NGO' AND c0.ngo_user_id = actor
      UNION ALL
      SELECT c0.claim_id, NULL::uuid, 'hubBatch', b.batch_id
      FROM public.hub_batches b JOIN public.listings l0 USING (batch_id)
      JOIN public.donation_claims c0 USING (listing_id)
      WHERE p_role = 'HUB_ADMIN' AND b.hub_id = p_hub AND l0.source_type = 'HUB_BATCH'
    ) s
    JOIN public.donation_claims c USING (claim_id)
    JOIN public.listings l ON l.listing_id = c.listing_id
    LEFT JOIN public.donations d ON d.donation_id = l.donation_id
    LEFT JOIN public.hub_batches b ON b.batch_id = l.batch_id
    LEFT JOIN public.donation_categories cat ON cat.category_id = b.batch_category_id
    LEFT JOIN public.community_hubs h ON h.hub_id = b.hub_id
    LEFT JOIN public.user_profiles source_actor ON
      (l.source_type = 'DIRECT_DONATION' AND source_actor.user_id = d.donor_user_id AND source_actor.role = 'DONOR')
      OR (l.source_type = 'HUB_BATCH' AND source_actor.user_id = h.admin_user_id AND source_actor.role = 'HUB_ADMIN')
  ), cases AS MATERIALIZED (
    SELECT rc.case_id, rc.claim_id, rc.opened_at, rc.resolved_at, rc.case_status,
      rc.evidence_round, rc.resolution_reason, c.claim_status, c.closed_at, c.close_reason,
      c.subject_label,
      rc.case_status = 'OPEN' AND rc.resolved_at IS NULL
        AND rc.review_requested_by IS NULL AND NOT EXISTS (
          SELECT 1 FROM public.claim_reconciliation_evidence e
          WHERE e.case_id = rc.case_id AND e.evidence_round = rc.evidence_round
            AND e.actor_user_id = actor
        ) AS awaiting_statement,
      CASE WHEN p_role = 'NGO' THEN c.counterpart ELSE ngo.user_id END AS counterpart,
      CASE p_role WHEN 'NGO' THEN 'ngoReconciliation'
        WHEN 'DONOR' THEN 'donorReconciliation' ELSE 'hubBatch' END AS dest,
      c.target_id AS dest_id
    FROM claims c JOIN public.claim_reconciliation_cases rc ON rc.claim_id = c.claim_id
      AND rc.listing_id = c.listing_id AND rc.source_type = c.source_type
      AND rc.donation_id IS NOT DISTINCT FROM c.direct_donation
    LEFT JOIN public.user_profiles ngo ON ngo.user_id = c.ngo_user_id AND ngo.role = 'NGO'
    WHERE p_role <> 'DONOR' OR c.source_type = 'DIRECT_DONATION'
  ), terminal_cases AS MATERIALIZED (
    SELECT c.*
    FROM cases c
    WHERE c.case_status IN ('RESOLVED_COLLECTED', 'RESOLVED_RELEASED')
      AND c.resolved_at BETWEEN c.opened_at AND statement_timestamp()
  ), reconciled_closures AS MATERIALIZED (
    -- The existing finalizers write these paired reasons on the same claim
    -- and case. Use their ordering as a consistency check, not a time match.
    SELECT c.claim_id
    FROM terminal_cases c
    WHERE c.closed_at BETWEEN c.opened_at AND c.resolved_at
      AND (
        (c.case_status = 'RESOLVED_COLLECTED' AND c.claim_status = 'COMPLETED'
          AND c.resolution_reason = 'BOTH_PARTIES_CONFIRMED_HANDOVER'
          AND c.close_reason = 'RECONCILED_HANDOVER_CONFIRMED')
        OR (c.case_status = 'RESOLVED_RELEASED' AND c.claim_status = 'RELEASED'
          AND (
            (c.resolution_reason = 'BOTH_PARTIES_CONFIRMED_NO_HANDOVER'
              AND c.close_reason IN ('RECONCILED_NO_HANDOVER', 'RECONCILED_STARTED_NO_HANDOVER'))
            OR (c.resolution_reason = 'ROUTE_INTERRUPTED_NO_HANDOVER'
              AND c.close_reason = 'ROUTE_INTERRUPTED_NO_HANDOVER')
          ))
      )
    GROUP BY c.claim_id
    HAVING count(*) = 1
  ), owned_routes AS MATERIALIZED (
    SELECT r.route_id, r.route_status, r.authorised_at, b.started_at, b.closed_at
    FROM public.pickup_routes r JOIN routing_private.bindings b USING (route_id)
    WHERE p_role = 'NGO' AND r.ngo_user_id = actor AND b.ngo_id = actor
      AND r.authorised_at IS NOT NULL AND r.route_status IN
        ('AUTHORISED','IN_PROGRESS','COMPLETED','CANCELLED','STALE','ABANDONED')
  ), acks AS MATERIALIZED (
    SELECT x.*, p_role = 'NGO' AS ngo_view,
      CASE x.counterpart_role WHEN 'DONOR' THEN 'donor' ELSE 'hub admin' END AS who
    FROM handover_private.subjects() x
    WHERE (p_role = 'NGO' AND x.ngo_user_id = actor)
       OR (p_role = 'DONOR' AND x.counterpart_role = 'DONOR' AND x.counterpart_user_id = actor)
  ), events AS (
    SELECT 'submitted:' || d.donation_id AS id, 'DONATION_SUBMITTED' AS kind,
      d.created_at AS at, 'Donation submitted' AS heading, 'Your donation was submitted.' AS body,
      'donation' AS dest, d.donation_id AS dest_id, false AS action
    FROM donations d
    UNION ALL
    SELECT 'booked:' || r.reservation_id, 'DROP_OFF_BOOKED', r.reserved_at,
      'Hub drop-off booked', 'A drop-off was booked for your donation.',
      CASE WHEN r.latest THEN 'dropOffPass' ELSE 'donation' END, r.donation_id, false
    FROM reservations r
    UNION ALL
    SELECT 'received:' || h.receipt_id, 'DONATION_RECEIVED', h.received_at,
      'Donation received at Hub', 'The Hub recorded receipt of your donation.',
      CASE WHEN r.latest THEN 'dropOffPass' ELSE 'donation' END, r.donation_id, false
    FROM reservations r JOIN public.hub_receipts h USING (reservation_id, donation_id, hub_id)
    UNION ALL
    SELECT x.prefix || c.claim_id || coalesce(':' || c.donor_target::text, ''), x.kind, x.at,
      x.heading, x.body, c.target_type, c.target_id, false
    FROM claims c
    CROSS JOIN LATERAL (VALUES
      ('claimed:', CASE p_role WHEN 'DONOR' THEN 'DONATION_CLAIMED' ELSE 'CLAIM_CONFIRMED' END,
        c.claimed_at, CASE p_role WHEN 'DONOR' THEN 'Donation claimed' ELSE 'Claim confirmed' END,
        CASE p_role WHEN 'DONOR' THEN 'An NGO claimed your donation.' ELSE 'Your pickup claim was confirmed.' END),
      ('collected:', CASE p_role WHEN 'DONOR' THEN 'DONATION_COLLECTED' ELSE 'PICKUP_COLLECTED' END,
        CASE WHEN c.claim_status = 'COMPLETED' THEN c.closed_at END,
        CASE p_role WHEN 'DONOR' THEN 'Donation collected' ELSE 'Pickup collected' END,
        CASE p_role WHEN 'DONOR' THEN 'The NGO reported collecting your donation.'
          ELSE 'You recorded this pickup as collected.' END),
      ('expired:', 'CLAIM_EXPIRED',
        CASE WHEN c.claim_status = 'EXPIRED' OR
          (c.claim_status = 'RELEASED' AND c.close_reason = 'EXPIRED_SAFE_RELEASE') THEN c.closed_at END,
        'Claim expired', 'The pickup claim was closed because it expired.'),
      ('released:', 'CLAIM_RELEASED',
        CASE WHEN c.claim_status = 'RELEASED' AND c.close_reason IS DISTINCT FROM 'EXPIRED_SAFE_RELEASE'
          THEN c.closed_at END, 'Claim released', 'The pickup claim was released.')
    ) x(prefix, kind, at, heading, body)
    WHERE p_role IN ('DONOR', 'NGO') AND x.at IS NOT NULL
      AND (x.prefix NOT IN ('released:', 'collected:') OR NOT EXISTS (
        SELECT 1 FROM reconciled_closures r WHERE r.claim_id = c.claim_id
      ))
    UNION ALL
    SELECT 'pickup-started:' || c.claim_id, 'PICKUP_STARTED', s.at, 'Pickup started',
      'The start of your pickup was recorded.',
      CASE WHEN managed.route_id IS NOT NULL THEN 'route' ELSE c.target_type END,
      coalesce(managed.route_id, c.target_id), false
    FROM claims c
    LEFT JOIN LATERAL (
      SELECT r.route_id, i.consumed_at
      FROM public.pickup_tasks t JOIN routing_private.items i USING (task_id)
      JOIN owned_routes r USING (route_id)
      WHERE t.claim_id = c.claim_id AND t.listing_id = c.listing_id
        AND t.ngo_user_id = actor AND i.consumed_at IS NOT NULL
      ORDER BY i.consumed_at, r.route_id
      LIMIT 1
    ) managed ON true
    CROSS JOIN LATERAL (
      SELECT least(
        (SELECT min(a.occurred_at) FROM public.audit_events a
         WHERE a.entity_type = 'CLAIM' AND a.entity_id = c.claim_id
           AND a.event_type = 'START_PICKUP' AND a.outcome = 'SUCCESS'),
        managed.consumed_at
      ) AS at
    ) s
    WHERE p_role = 'NGO' AND s.at IS NOT NULL
    UNION ALL
    SELECT x.prefix || r.route_id, x.kind, x.at, x.heading, x.body, 'route', r.route_id, false
    FROM owned_routes r
    CROSS JOIN LATERAL (VALUES
      ('route-authorized:', 'ROUTE_AUTHORIZED', r.authorised_at, 'Route authorized', 'Your pickup route was authorized.'),
      ('route-started:', 'ROUTE_STARTED', r.started_at, 'Route started', 'Your pickup route started.'),
      ('route-closed:', CASE WHEN r.route_status = 'COMPLETED' THEN 'ROUTE_COMPLETED' ELSE 'ROUTE_CLOSED' END,
        CASE WHEN r.route_status IN ('COMPLETED','CANCELLED','STALE','ABANDONED') THEN r.closed_at END,
        CASE WHEN r.route_status = 'COMPLETED' THEN 'Route completed' ELSE 'Route closed' END,
        'Your pickup route was closed.')
    ) x(prefix, kind, at, heading, body)
    WHERE x.at IS NOT NULL
    UNION ALL
    SELECT 'review:' || c.case_id, 'HANDOVER_REVIEW', c.opened_at, 'Handover review opened',
      CASE WHEN c.awaiting_statement THEN 'Review the handover details.' ELSE 'A handover review was opened.' END,
      c.dest, c.dest_id, c.awaiting_statement
    FROM cases c WHERE p_role <> 'HUB_ADMIN'
    UNION ALL
    SELECT 'statement:' || c.case_id || ':' || e.evidence_round, 'HANDOVER_STATEMENT_RECEIVED', min(e.submitted_at),
      'Handover statement received', 'The other party submitted a handover statement.', c.dest, c.dest_id, false
    FROM cases c JOIN public.claim_reconciliation_evidence e ON e.case_id = c.case_id
      AND e.actor_user_id = c.counterpart AND e.actor_user_id <> actor
    WHERE e.submitted_at >= c.opened_at AND (c.resolved_at IS NULL OR e.submitted_at <= c.resolved_at)
      AND NOT EXISTS (
        SELECT 1 FROM terminal_cases t WHERE t.case_id = c.case_id
          AND t.evidence_round = e.evidence_round
      )
    GROUP BY c.case_id, e.evidence_round, c.dest, c.dest_id
    UNION ALL
    SELECT 'resolved:' || c.case_id, 'HANDOVER_RESOLVED', c.resolved_at,
      CASE WHEN c.case_status = 'RESOLVED_COLLECTED'
        THEN 'Handover resolved — collected' ELSE 'Handover resolved — not collected' END,
      'The handover review for ' || c.subject_label ||
        CASE WHEN c.case_status = 'RESOLVED_COLLECTED' THEN ' confirmed collection.'
          ELSE ' was resolved without collection.' END,
      c.dest, c.dest_id, false
    FROM terminal_cases c
    UNION ALL
    SELECT 'handover-request:' || k.claim_id, 'HANDOVER_CONFIRMATION_REQUESTED', k.completed_at,
      'Confirm handover',
      format('%s reported collecting %s. Please confirm by %s.', k.ngo_name, k.reference,
        handover_private.myt(k.deadline)),
      'donation', k.donation_id, k.status = 'AWAITING_CONFIRMATION'
    FROM acks k WHERE NOT k.ngo_view AND k.status IN ('AWAITING_CONFIRMATION','CONFIRMED','DISPUTED','UNACKNOWLEDGED')
    UNION ALL
    SELECT 'handover-answer:' || k.claim_id,
      CASE WHEN k.handed_over THEN 'HANDOVER_CONFIRMED' ELSE 'HANDOVER_DISPUTED' END, k.acknowledged_at,
      CASE WHEN k.handed_over THEN 'Handover confirmed' ELSE 'Handover disputed' END,
      CASE WHEN k.handed_over
        THEN format('The %s confirmed the handover of %s.', k.who, k.reference)
        ELSE format('The %s says %s was not handed over (%s). Respond by %s.', k.who, k.reference,
          handover_private.reason_label(k.reason), handover_private.myt(k.response_deadline)) END,
      'claim', k.claim_id, k.dispute_state IS NOT DISTINCT FROM 'AWAITING_NGO'
    FROM acks k WHERE k.ngo_view AND k.acknowledged_at IS NOT NULL
    UNION ALL
    SELECT 'handover-response:' || k.claim_id, 'HANDOVER_DISPUTE_RESPONSE', k.ngo_responded_at,
      'NGO responded to your dispute',
      CASE WHEN k.ngo_collected
        THEN format('%s states it collected %s. Both statements stay on record.', k.ngo_name, k.reference)
        ELSE format('%s confirmed it did not collect %s.', k.ngo_name, k.reference) END,
      'donation', k.donation_id, false
    FROM acks k WHERE NOT k.ngo_view AND k.ngo_responded_at IS NOT NULL
    UNION ALL
    SELECT 'handover-unacknowledged:' || k.claim_id, 'HANDOVER_UNACKNOWLEDGED', k.deadline,
      'Handover not confirmed',
      format('No confirmation was recorded for %s within 24 hours.', k.reference),
      CASE WHEN k.ngo_view THEN 'claim' ELSE 'donation' END,
      CASE WHEN k.ngo_view THEN k.claim_id ELSE k.donation_id END, false
    FROM acks k WHERE k.status = 'UNACKNOWLEDGED'
    UNION ALL
    SELECT a.event_key, a.event_type, a.occurred_at, a.title, a.message,
      CASE WHEN a.donation_id IS NOT NULL THEN 'hubDonation'
        WHEN a.batch_id IS NOT NULL THEN 'hubBatch' END,
      coalesce(a.donation_id, a.batch_id), a.needs_action
    FROM unnest(CASE WHEN p_role = 'HUB_ADMIN' THEN ARRAY[p_hub] ELSE ARRAY[]::uuid[] END) hub(id)
    CROSS JOIN LATERAL public.get_my_hub_activity(hub.id, 200) a
    WHERE a.event_type NOT IN ('CLAIM_ENDED', 'BATCH_COLLECTED') OR NOT EXISTS (
      SELECT 1 FROM reconciled_closures r WHERE a.event_key = 'CLOSED:' || r.claim_id
    )
  )
  SELECT e.id, e.kind, e.at, e.heading, e.body, e.dest,
    CASE WHEN e.dest IS NOT NULL THEN e.dest_id END, e.action
  FROM events e
  WHERE e.at IS NOT NULL AND e.at <= statement_timestamp()
    AND (p_before_at IS NULL OR e.at < p_before_at
      OR (e.at = p_before_at AND e.id COLLATE "C" > p_before_id COLLATE "C"))
  ORDER BY e.at DESC, e.id COLLATE "C"
  LIMIT greatest(1, least(coalesce(p_limit, 50), 100));
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_my_hub_activity(p_hub uuid, p_limit integer DEFAULT 50)
 RETURNS TABLE(event_key text, event_type text, occurred_at timestamp with time zone, title text, message text, donation_id uuid, batch_id uuid, needs_action boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
declare v_since timestamptz := statement_timestamp() - interval '30 days';
begin
  perform public.geolock_assert_my_hub(p_hub);
  return query
  with res as (
    select r.*, d.title, d.updated_at as donation_updated_at,
      public.geolock_hub_dropoff_status(r.reservation_status, r.expires_at,
        exists (select 1 from public.hub_receipts hr where hr.reservation_id = r.reservation_id)) as eff
    from public.hub_reservations r join public.donations d using (donation_id)
    where r.hub_id = p_hub and r.reserved_at > v_since - interval '1 day'
  ), claims as (
    select c.*, b.batch_id, trim_scale(b.batch_weight_kg) as batch_kg, cat.category_name,
      coalesce(n.ngo_name, 'An NGO') as ngo
    from public.hub_batches b
    join public.listings l on l.batch_id = b.batch_id
    join public.donation_claims c on c.listing_id = l.listing_id
    left join public.ngo_profiles n on n.user_id = c.ngo_user_id
    left join public.donation_categories cat on cat.category_id = b.batch_category_id
    where b.hub_id = p_hub
  ), ev as (
    select 'BOOKED:' || x.reservation_id as k, 'DROP_OFF_BOOKED' as t, x.reserved_at as at,
      'New drop-off booked' as ti,
      format('%s · %s kg · ref %s · arrive before %s', x.title, trim_scale(x.reserved_weight_kg),
        public.geolock_hub_reference(x.reservation_id),
        to_char(x.expires_at at time zone 'Asia/Kuala_Lumpur', 'HH24:MI')) as msg,
      x.donation_id as did, null::uuid as bid, x.eff = 'AWAITING' as act
    from res x
    union all
    select 'EXPIRED:' || x.reservation_id, 'DROP_OFF_EXPIRED', x.expires_at,
      'Drop-off not made',
      format('%s · reservation expired, %s kg released', x.title, trim_scale(x.reserved_weight_kg)),
      x.donation_id, null, false
    from res x where x.eff = 'EXPIRED'
    union all
    select 'CANCELLED:' || x.reservation_id, 'DROP_OFF_CANCELLED',
      coalesce((select max(a.occurred_at) from public.audit_events a
        where a.entity_type = 'DONATION' and a.entity_id = x.donation_id
          and a.event_type like 'CANCEL%' and a.outcome = 'SUCCESS'), x.donation_updated_at),
      'Donor cancelled', format('%s · %s kg released', x.title, trim_scale(x.reserved_weight_kg)),
      x.donation_id, null, false
    from res x where x.eff = 'CANCELLED'
    union all
    select 'RECEIVED:' || hr.receipt_id, 'DONATION_RECEIVED', hr.received_at,
      'Donation received', format('%s · %s kg stored', d.title, trim_scale(hr.received_weight_kg)),
      hr.donation_id, null, false
    from public.hub_receipts hr join public.donations d using (donation_id)
    where hr.hub_id = p_hub
    union all
    select 'PUBLISHED:' || b.batch_id, 'BATCH_PUBLISHED', b.published_at,
      'Batch listed for NGOs',
      format('%s donations · %s kg · %s', b.batch_donation_count, trim_scale(b.batch_weight_kg),
        coalesce(cat.category_name, 'batch')),
      null, b.batch_id, false
    from public.hub_batches b
    left join public.donation_categories cat on cat.category_id = b.batch_category_id
    where b.hub_id = p_hub and b.published_at is not null
    union all
    select 'CLAIMED:' || c.claim_id, 'BATCH_CLAIMED', c.claimed_at, 'Batch claimed',
      format('%s claimed the %s batch (%s kg)', c.ngo, coalesce(c.category_name, ''),
        c.batch_kg),
      null, c.batch_id, c.claim_status = 'ACTIVE'
    from claims c
    union all
    select 'PICKUP:' || c.claim_id, 'PICKUP_STARTED', a.occurred_at, 'NGO on the way',
      format('%s started the pickup of the %s batch', c.ngo, coalesce(c.category_name, '')),
      null, c.batch_id, c.claim_status = 'ACTIVE'
    from claims c
    join lateral (select max(a1.occurred_at) as occurred_at from public.audit_events a1
      where a1.entity_type = 'CLAIM' and a1.entity_id = c.claim_id
        and a1.event_type = 'START_PICKUP' and a1.outcome = 'SUCCESS') a on a.occurred_at is not null
    union all
    select 'CLOSED:' || c.claim_id,
      case when c.claim_status = 'COMPLETED' then 'BATCH_COLLECTED' else 'CLAIM_ENDED' end,
      c.closed_at,
      case when c.claim_status = 'COMPLETED' then 'NGO reported batch collected' else 'Claim ended' end,
      case when c.claim_status = 'COMPLETED'
        then format('%s reported collecting the %s batch', c.ngo, coalesce(c.category_name, ''))
        else format('%s''s claim %s; the batch is open to NGOs again', c.ngo,
          lower(c.claim_status)) end,
      null, c.batch_id, false
    from claims c
    where c.closed_at is not null
      and c.claim_status in ('COMPLETED','RELEASED','EXPIRED','CANCELLED')
    union all
    select 'CASE:' || rc.case_id, 'HANDOVER_REVIEW', rc.opened_at,
      'Handover needs confirmation',
      format('Confirm whether %s collected the %s batch', c.ngo, coalesce(c.category_name, '')),
      null, c.batch_id, rc.case_status = 'OPEN'
    from public.claim_reconciliation_cases rc join claims c using (claim_id)
    union all
    select 'ACK_REQUEST:' || k.claim_id, 'HANDOVER_CONFIRMATION_REQUESTED', k.completed_at,
      'Confirm batch handover',
      format('%s reported collecting %s. Please confirm by %s.', k.ngo_name, k.reference,
        handover_private.myt(k.deadline)),
      null, k.batch_id, k.status = 'AWAITING_CONFIRMATION'
    from handover_private.subjects() k
    where k.counterpart_role = 'HUB_ADMIN' and k.hub_id = p_hub
      and k.status in ('AWAITING_CONFIRMATION','CONFIRMED','DISPUTED','UNACKNOWLEDGED')
    union all
    select 'ACK_RESPONSE:' || k.claim_id, 'HANDOVER_DISPUTE_RESPONSE', k.ngo_responded_at,
      'NGO responded to your dispute',
      case when k.ngo_collected
        then format('%s states it collected %s. Both statements stay on record.', k.ngo_name, k.reference)
        else format('%s confirmed it did not collect %s.', k.ngo_name, k.reference) end,
      null, k.batch_id, false
    from handover_private.subjects() k
    where k.counterpart_role = 'HUB_ADMIN' and k.hub_id = p_hub and k.ngo_responded_at is not null
    union all
    select 'ACK_UNACKNOWLEDGED:' || k.claim_id, 'HANDOVER_UNACKNOWLEDGED', k.deadline,
      'Handover not confirmed',
      format('No confirmation was recorded for %s within 24 hours.', k.reference),
      null, k.batch_id, false
    from handover_private.subjects() k
    where k.counterpart_role = 'HUB_ADMIN' and k.hub_id = p_hub and k.status = 'UNACKNOWLEDGED'
  )
  select ev.k, ev.t, ev.at, ev.ti, ev.msg, ev.did, ev.bid, ev.act
  from ev
  where ev.at is not null and ev.at > v_since and ev.at <= statement_timestamp() + interval '1 minute'
  order by ev.at desc, ev.k
  limit greatest(1, least(coalesce(p_limit, 50), 200));
end $function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA handover_private FROM PUBLIC;
REVOKE ALL ON TABLE handover_private.config FROM PUBLIC;
DO $g$ DECLARE r text; f text; BEGIN
  FOREACH f IN ARRAY ARRAY['public.acknowledge_my_handover(uuid,boolean,text,uuid)',
    'public.respond_to_my_handover_dispute(uuid,boolean,text,uuid)',
    'public.get_my_handover_acknowledgements(text,uuid,uuid)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', f);
    FOREACH r IN ARRAY ARRAY['anon','service_role'] LOOP
      IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
        EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I', f, r);
      END IF;
    END LOOP;
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f);
  END LOOP;
END $g$;

DO $check$
BEGIN
  IF has_function_privilege('anon','public.acknowledge_my_handover(uuid,boolean,text,uuid)','EXECUTE')
  OR NOT has_function_privilege('authenticated','public.acknowledge_my_handover(uuid,boolean,text,uuid)','EXECUTE')
  OR NOT has_function_privilege('authenticated','public.respond_to_my_handover_dispute(uuid,boolean,text,uuid)','EXECUTE')
  OR NOT has_function_privilege('authenticated','public.get_my_handover_acknowledgements(text,uuid,uuid)','EXECUTE')
  OR has_table_privilege('authenticated','public.handover_acknowledgements','SELECT')
  OR has_schema_privilege('authenticated','handover_private','USAGE')
  OR NOT has_function_privilege('authenticated','public.get_my_notification_feed(text,uuid,integer,timestamp with time zone,text)','EXECUTE')
  OR EXISTS (SELECT 1 FROM public.handover_acknowledgements) THEN
    RAISE EXCEPTION 'HANDOVER_ACK_POSTCHECK_FAILED';
  END IF;
END $check$;

COMMIT;
