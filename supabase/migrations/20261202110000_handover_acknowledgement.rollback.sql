-- Rollback of 20261202110000_handover_acknowledgement.sql (LOCAL ONLY).
-- Restores the exact previous notification feed and hub activity bodies and removes the RPCs.
-- Recorded acknowledgements are evidence: if any exist, the table, its trigger and the config
-- are kept (read by nothing once the RPCs are gone); otherwise everything is removed.
BEGIN;
DROP FUNCTION public.acknowledge_my_handover(uuid,boolean,text,uuid);
DROP FUNCTION public.respond_to_my_handover_dispute(uuid,boolean,text,uuid);
DROP FUNCTION public.get_my_handover_acknowledgements(text,uuid,uuid);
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
        'Collection was confirmed.'),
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
      case when c.claim_status = 'COMPLETED' then 'Batch collected' else 'Claim ended' end,
      case when c.claim_status = 'COMPLETED'
        then format('%s collected the %s batch', c.ngo, coalesce(c.category_name, ''))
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
  )
  select ev.k, ev.t, ev.at, ev.ti, ev.msg, ev.did, ev.bid, ev.act
  from ev
  where ev.at is not null and ev.at > v_since and ev.at <= statement_timestamp() + interval '1 minute'
  order by ev.at desc, ev.k
  limit greatest(1, least(coalesce(p_limit, 50), 200));
end $function$;
DROP FUNCTION handover_private.subjects();
DROP FUNCTION handover_private.reason_label(text);
DROP FUNCTION handover_private.myt(timestamptz);
DO $rb$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.handover_acknowledgements) THEN
    DROP TABLE public.handover_acknowledgements;
    DROP FUNCTION handover_private.guard_acknowledgement();
    DROP TABLE handover_private.config;
    DROP SCHEMA handover_private;
  ELSE
    RAISE NOTICE 'handover_acknowledgements kept: % recorded statements', (SELECT count(*) FROM public.handover_acknowledgements);
  END IF;
END $rb$;
COMMIT;
