-- Rollback for 20261202100000_early_no_handover.sql.
-- Restores the reviewed coord_blocker and get_my_claim_coordination bodies and removes the
-- report RPC. NGO-reported cases that are still open stay open as ordinary reconciliation
-- cases: after rollback they again need lease expiry before a NO decision (fail-safe).
-- Their report columns are dropped only when no such case exists; otherwise they are kept
-- (rollback refuses to drop evidence) and the trigger keeps them immutable.
BEGIN;
DROP FUNCTION IF EXISTS public.report_my_unsuccessful_pickup(uuid,text,uuid);
CREATE OR REPLACE FUNCTION routing_private.coord_blocker(p_claim uuid, p_handover boolean)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE c public.donation_claims%rowtype; le public.claim_leases%rowtype; l public.listings%rowtype; t public.pickup_tasks%rowtype;
 rc public.claim_reconciliation_cases%rowtype; i routing_private.items%rowtype; b routing_private.bindings%rowtype; obs jsonb; v jsonb;
BEGIN
 SELECT * INTO c FROM public.donation_claims WHERE claim_id=p_claim; SELECT * INTO le FROM public.claim_leases WHERE claim_id=p_claim;
 SELECT * INTO l FROM public.listings WHERE listing_id=c.listing_id; SELECT * INTO t FROM public.pickup_tasks WHERE claim_id=p_claim;
 SELECT * INTO rc FROM public.claim_reconciliation_cases WHERE claim_id=p_claim;
 IF c.claim_id IS NULL OR le.lease_id IS NULL OR l.listing_id IS NULL OR t.task_id IS NULL OR rc.case_id IS NULL THEN RETURN 'AUTHORITATIVE_ASSOCIATION_MISSING'; END IF;
 IF c.claim_status<>'RECONCILIATION_REQUIRED' OR le.lease_status<>'RECONCILIATION_REQUIRED' OR l.listing_status<>'CLAIMED'
 OR rc.case_status NOT IN('OPEN','MANUAL_REVIEW') OR rc.listing_id IS DISTINCT FROM c.listing_id OR rc.source_type IS DISTINCT FROM l.source_type OR rc.donation_id IS DISTINCT FROM l.donation_id OR t.ngo_user_id IS DISTINCT FROM c.ngo_user_id OR rc.resolved_at IS NOT NULL THEN RETURN 'RECONCILIATION_STATE_MISMATCH'; END IF;
 IF routing_private.coord_counterpart(p_claim) IS NULL OR routing_private.coord_counterpart(p_claim)=c.ngo_user_id THEN RETURN 'PARTICIPANT_CONFLICT'; END IF;
 IF rc.review_requested_by IS NOT NULL THEN RETURN 'JOINT_REVIEW_ACCEPTANCE_PENDING'; END IF;
 IF rc.evidence_round>1 AND rc.review_context IS DISTINCT FROM routing_private.coord_context(p_claim) THEN RETURN 'REVIEW_CONTEXT_CHANGED'; END IF;
 v:=routing_private.coord_votes(p_claim);
 IF (v->>'count')::int<>2 OR (v->>'valid')::int<>2 THEN RETURN 'AWAITING_COUNTERPART'; END IF;
 IF (v->>'yes')::int NOT IN(0,2) THEN RETURN 'PARTY_EVIDENCE_CONFLICT'; END IF;
 IF ((v->>'yes')::int=2) IS DISTINCT FROM p_handover THEN RETURN 'PARTY_EVIDENCE_CONFLICT'; END IF;
 SELECT * INTO i FROM routing_private.items WHERE task_id=t.task_id AND released_at IS NULL;
 IF i.task_id IS NOT NULL THEN
  SELECT * INTO b FROM routing_private.bindings WHERE route_id=i.route_id;
  IF b.closed_at IS NOT NULL OR b.ngo_id IS DISTINCT FROM c.ngo_user_id OR NOT EXISTS(SELECT 1 FROM public.pickup_routes r
   WHERE r.route_id=i.route_id AND r.ngo_user_id=b.ngo_id AND r.vehicle_id=b.vehicle_id AND r.validation_reference=b.candidate_id::text AND r.route_status IN('AUTHORISED','IN_PROGRESS'))
  OR NOT EXISTS(SELECT 1 FROM public.active_task_route_assignments WHERE route_id=i.route_id AND task_id=t.task_id)
  OR NOT EXISTS(SELECT 1 FROM public.pickup_route_stops WHERE route_id=i.route_id AND task_id=t.task_id AND stop_order=i.ordinal)
  THEN RETURN 'ROUTE_BINDING_DRIFT'; END IF;
  IF EXISTS(SELECT 1 FROM resolution_private.cases WHERE route_id=i.route_id AND status IN('AWAITING_EVIDENCE','MANUAL_REVIEW'))
   OR EXISTS(SELECT 1 FROM resolution_private.incidents inc JOIN resolution_private.cases r USING(case_id) WHERE r.route_id=i.route_id)
   OR EXISTS(SELECT 1 FROM resolution_private.evidence e JOIN resolution_private.cases r USING(case_id) WHERE r.route_id=i.route_id AND e.task_id=t.task_id AND e.assertion='HANDOVER_TO_NGO_CONFIRMED' AND NOT p_handover)
  THEN RETURN 'UNRESOLVED_CUSTODY_OR_INCIDENT'; END IF;
 END IF;
 obs:=routing_private.observe_task(t.task_id);
 IF obs IS NULL OR coalesce(jsonb_array_length(obs->'donations'),0)=0 THEN RETURN 'SOURCE_SET_MISSING'; END IF;
 IF l.source_type='HUB_BATCH' AND (NOT EXISTS(SELECT 1 FROM public.hub_batch_members WHERE batch_id=l.batch_id AND membership_status='ACTIVE')
  OR EXISTS(SELECT 1 FROM public.hub_batch_members m LEFT JOIN public.hub_inventory hi USING(donation_id) WHERE m.batch_id=l.batch_id AND m.membership_status='ACTIVE' AND hi.inventory_status IS DISTINCT FROM CASE WHEN t.task_status='COLLECTED' THEN 'COLLECTED' ELSE 'BATCHED' END)) THEN RETURN 'BATCH_CUSTODY_CONFLICT'; END IF;
 IF p_handover THEN
  IF t.task_status NOT IN('DISPATCHED','COLLECTED') OR EXISTS(SELECT 1 FROM jsonb_array_elements(obs->'donations') d WHERE d->>'donation_status' NOT IN('PICKUP_IN_PROGRESS','COLLECTED'))
   OR (SELECT count(DISTINCT d->>'donation_status') FROM jsonb_array_elements(obs->'donations') d)<>1 THEN RETURN 'HANDOVER_SOURCE_STATE_CONFLICT'; END IF;
 ELSE
  IF t.task_status NOT IN('CONFIRMED','PLANNED','DISPATCHED') OR i.collected_at IS NOT NULL
   OR EXISTS(SELECT 1 FROM public.audit_events WHERE claim_id=p_claim AND outcome='SUCCESS' AND (event_type='COMPLETE_PICKUP' OR resulting_state IN('COLLECTED','COMPLETED')))
   OR EXISTS(SELECT 1 FROM jsonb_array_elements(obs->'donations') d WHERE d->>'donation_status' IS DISTINCT FROM CASE WHEN t.task_status='DISPATCHED' THEN 'PICKUP_IN_PROGRESS' ELSE 'CLAIMED' END)
  THEN RETURN 'RECORDED_COLLECTION_OR_SOURCE_CONFLICT'; END IF;
  IF t.task_status IN('PLANNED','DISPATCHED') AND (i.task_id IS NULL OR (t.task_status='DISPATCHED' AND (i.consumed_at IS NULL OR b.started_at IS NULL OR i.dispatch_xid IS NULL))) THEN RETURN 'MANAGED_DISPATCH_EVIDENCE_REQUIRED'; END IF;
  IF le.expires_at>statement_timestamp() THEN RETURN 'LEASE_NOT_EXPIRED'; END IF;
 END IF;
 RETURN NULL;
END $function$;

CREATE OR REPLACE FUNCTION public.get_my_claim_coordination(p_claim uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE rc public.claim_reconciliation_cases%rowtype; v jsonb; mine boolean; n int; blocked text;
BEGIN
 IF NOT routing_private.reconciliation_participant(p_claim) THEN RAISE EXCEPTION 'RECONCILIATION_PARTICIPANT_ONLY'; END IF;
 SELECT * INTO STRICT rc FROM public.claim_reconciliation_cases WHERE claim_id=p_claim;
 v:=routing_private.coord_votes(p_claim); n:=(v->>'count')::int;
 blocked:=routing_private.coord_blocker(p_claim,(v->>'yes')::int=2);
 mine:=EXISTS(SELECT 1 FROM public.claim_reconciliation_evidence WHERE case_id=rc.case_id AND evidence_round=rc.evidence_round AND actor_user_id=auth.uid());
 RETURN jsonb_build_object('contract','geolock.claim-coordination.v2','claim_id',p_claim,'case_id',rc.case_id,'case_status',rc.case_status,
 'evidence_round',rc.evidence_round,'evidence_version',rc.evidence_version,'blocker',CASE WHEN rc.resolved_at IS NULL THEN blocked ELSE NULL END,
 'can_submit',rc.resolved_at IS NULL AND rc.review_requested_by IS NULL AND NOT mine AND (rc.evidence_round=1 OR rc.review_context IS NOT DISTINCT FROM routing_private.coord_context(p_claim)),
 'can_resolve',rc.resolved_at IS NULL AND blocked IS NULL,
 'can_request_review',routing_private.coord_can_review(p_claim),
 'can_accept_review',rc.resolved_at IS NULL AND rc.review_requested_by IS NOT NULL AND rc.review_requested_by<>auth.uid(),
 'review_waiting',rc.review_requested_by=auth.uid(),
 'statements',(SELECT coalesce(jsonb_agg(jsonb_build_object('round',e.evidence_round,'participant',CASE WHEN e.actor_user_id=c.ngo_user_id THEN 'NGO' ELSE 'Source' END,'handover_confirmed',e.handover_confirmed,'submitted_at',e.submitted_at) ORDER BY e.evidence_round,e.submitted_at),'[]') FROM public.claim_reconciliation_evidence e JOIN public.donation_claims c ON c.claim_id=p_claim WHERE e.case_id=rc.case_id));
END $function$;

DO $r$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.claim_reconciliation_cases WHERE origin IS NOT NULL) THEN
    DROP TRIGGER IF EXISTS claim_reconciliation_report_immutable ON public.claim_reconciliation_cases;
    DROP FUNCTION IF EXISTS routing_private.guard_reconciliation_report();
    ALTER TABLE public.claim_reconciliation_cases
      DROP CONSTRAINT IF EXISTS claim_reconciliation_report_check,
      DROP CONSTRAINT IF EXISTS claim_reconciliation_origin_check,
      DROP COLUMN IF EXISTS reported_at, DROP COLUMN IF EXISTS reported_by,
      DROP COLUMN IF EXISTS report_reason, DROP COLUMN IF EXISTS origin;
  END IF;
END $r$;
COMMIT;
