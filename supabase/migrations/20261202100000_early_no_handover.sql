-- GeoLock Hub: Option B — early mutual no-handover for an unsuccessful dispatched pickup
-- (local implementation, NOT deployed; requires approval of the Coordination Authority
-- Contract amendment below).
--
-- 1. public.report_my_unsuccessful_pickup(p_claim, p_reason, p_request)
--    NGO only, for its own route's CURRENT DISPATCHED stop while claim and lease are ACTIVE
--    and unexpired. In one transaction, under the managed route lock order:
--      * claim and lease -> RECONCILIATION_REQUIRED (exactly as lease-expiry recovery does);
--      * one claim_reconciliation_cases row, case_status OPEN, origin
--        'NGO_REPORTED_NO_HANDOVER', report_reason, reported_by, reported_at (immutable);
--      * the NGO's immutable round-1 statement handover_confirmed=false;
--      * audit events REPORT_UNSUCCESSFUL_PICKUP and CLAIM_RECONCILIATION_EVIDENCE.
--    It releases NOTHING: task stays DISPATCHED, donations PICKUP_IN_PROGRESS, hub inventory
--    BATCHED, listing CLAIMED, route item unreleased. Idempotent per (actor, request).
-- 2. Coordination Authority Contract amendment (routing_private.coord_blocker):
--    'LEASE_NOT_EXPIRED' no longer blocks a NO-handover decision for a case whose origin is
--    'NGO_REPORTED_NO_HANDOVER'. Everything else is unchanged: two valid statements (owning
--    NGO + true donor / hub admin), unanimous NO, custody, batch inventory, source-state,
--    recorded-collection, managed-dispatch and route-binding checks. Mixed statements still
--    go to MANUAL_REVIEW; two YES still collect through permit_reconciled_collection.
--    The release itself is the unchanged coord_decide path; the started stop then requires
--    the existing depot checkpoint before any other stop can be dispatched.
-- 3. public.get_my_claim_coordination: additive fields origin, report_reason, reported_at.
--
-- Unchanged: routing policy v4, CP-SAT, the 360-minute lease, complete_pickup, start_pickup,
-- recover_expired_claims (skips the reported claim: it is no longer ACTIVE), check_remaining,
-- the depot checkpoint, submit/review/resolve reconciliation RPCs.
-- Rollback: 20261202100000_early_no_handover.rollback.sql
BEGIN;

DO $guard$
DECLARE f record;
BEGIN
  IF to_regprocedure('public.report_my_unsuccessful_pickup(uuid,text,uuid)') IS NOT NULL
  OR EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public'
             AND table_name='claim_reconciliation_cases' AND column_name='origin') THEN
    RAISE EXCEPTION 'EARLY_NO_HANDOVER_ALREADY_APPLIED';
  END IF;
  -- Reviewed deployed bodies (CR removed).
  FOR f IN SELECT * FROM (VALUES
    ('routing_private.coord_blocker(uuid,boolean)','392d24983f2a2883c70dd50259e91d61'),
    ('public.get_my_claim_coordination(uuid)','5c3857789e3e22110719ff363373db8f'),
    ('routing_private.coord_decide(uuid,uuid)','69fcdab19e8d9bcac672e6456cf534ff'),
    ('routing_private.coord_votes(uuid)','423391e3314effde9bd084cbacf75d25'),
    ('routing_private.coord_counterpart(uuid)','2bf12a1fd6aa4dc27da82f0bcbd01bfb'),
    ('routing_private.coord_immutable_evidence()','54659c2e7de098af177a46bcce11dd7b'),
    ('routing_private.lock_route(uuid,boolean)','ebc10b61666e492afd7bbbd23f0e7448'),
    ('routing_private.lock_reconciliation_scope(uuid)','618ea50c0c300e98098cfa62333a8608'),
    ('routing_private.check_remaining(uuid,uuid,timestamp with time zone)','04d21598d1f5db0804b0319260e5bd2b'),
    ('routing_private.coord_checkpoint_required(uuid)','040eb1c587b609bdc2c7c5c880ca5d95'),
    ('public.submit_claim_reconciliation_v2(uuid,boolean,integer,bigint,uuid)','07be1bb35ed84b21f9acda69b7c35b16'),
    ('public.complete_pickup(uuid,boolean)','26f0cd8cebe783c65b45e05649693860'),
    ('public.recover_expired_claims(integer)','84ecbf51d1ba2a2db203e92353d4f5d2'),
    ('resolution_private.receipt(text,uuid,text,jsonb)','93cc5a0866ca81b66513e7986a7c1a29'),
    ('resolution_private.save_receipt(text,uuid,text,jsonb,jsonb)','de64d3d69fe99d9d3c1a073ac5a01711')) v(fn, h) LOOP
    IF to_regprocedure(f.fn) IS NULL
    OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid=to_regprocedure(f.fn)),chr(13),'')) <> f.h THEN
      RAISE EXCEPTION 'EARLY_NO_HANDOVER_UNEXPECTED_BASE: % differs from the reviewed version', f.fn;
    END IF;
  END LOOP;
END $guard$;

ALTER TABLE public.claim_reconciliation_cases
  ADD COLUMN origin text,
  ADD COLUMN report_reason text,
  ADD COLUMN reported_by uuid,
  ADD COLUMN reported_at timestamptz,
  ADD CONSTRAINT claim_reconciliation_origin_check CHECK (origin IS NULL OR origin='NGO_REPORTED_NO_HANDOVER'),
  ADD CONSTRAINT claim_reconciliation_report_check CHECK (
    (origin IS NULL AND report_reason IS NULL AND reported_by IS NULL AND reported_at IS NULL)
    OR (origin='NGO_REPORTED_NO_HANDOVER' AND reported_by IS NOT NULL AND reported_at IS NOT NULL
        AND report_reason IN ('SOURCE_UNAVAILABLE','ITEMS_NOT_READY','HANDOVER_REFUSED','OTHER')));

-- The report is evidence: once written it can never change.
CREATE FUNCTION routing_private.guard_reconciliation_report() RETURNS trigger
 LANGUAGE plpgsql SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
BEGIN
  IF ROW(NEW.origin,NEW.report_reason,NEW.reported_by,NEW.reported_at)
     IS DISTINCT FROM ROW(OLD.origin,OLD.report_reason,OLD.reported_by,OLD.reported_at) THEN
    RAISE EXCEPTION 'UNSUCCESSFUL_PICKUP_REPORT_IMMUTABLE';
  END IF;
  RETURN NEW;
END
$function$;
CREATE TRIGGER claim_reconciliation_report_immutable BEFORE UPDATE ON public.claim_reconciliation_cases
  FOR EACH ROW EXECUTE FUNCTION routing_private.guard_reconciliation_report();

CREATE FUNCTION public.report_my_unsuccessful_pickup(p_claim uuid, p_reason text, p_request uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  ngo uuid := auth.uid();
  actor text := 'user:'||auth.uid();
  payload jsonb := jsonb_build_object('claim',p_claim,'reason',p_reason);
  prior jsonb; result jsonb; decision jsonb;
  rid uuid; b routing_private.bindings%rowtype; i routing_private.items%rowtype;
  t public.pickup_tasks%rowtype; c public.donation_claims%rowtype; le public.claim_leases%rowtype;
  l public.listings%rowtype; r public.pickup_routes%rowtype; obs jsonb; counterpart uuid; v_case uuid;
BEGIN
  IF ngo IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF p_claim IS NULL OR p_request IS NULL THEN RAISE EXCEPTION 'CLAIM_AND_REQUEST_REQUIRED'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_profiles WHERE user_id=ngo AND role='NGO') THEN
    RAISE EXCEPTION 'NGO_ROLE_REQUIRED';
  END IF;
  -- Idempotency: the same actor and request replays its first result; the same request
  -- with a different claim or reason is a conflict.
  prior := resolution_private.receipt(actor,p_request,'UNSUCCESSFUL_PICKUP_REPORT',payload);
  IF prior IS NOT NULL THEN RETURN prior; END IF;
  IF p_reason IS NULL OR p_reason NOT IN ('SOURCE_UNAVAILABLE','ITEMS_NOT_READY','HANDOVER_REFUSED','OTHER') THEN
    RAISE EXCEPTION 'UNSUCCESSFUL_PICKUP_REASON_REQUIRED';
  END IF;

  SELECT i2.route_id INTO rid FROM routing_private.items i2 JOIN public.pickup_tasks t2 USING(task_id)
   WHERE t2.claim_id=p_claim AND i2.released_at IS NULL;
  IF rid IS NULL OR NOT EXISTS (SELECT 1 FROM routing_private.bindings WHERE route_id=rid AND ngo_id=ngo) THEN
    RAISE EXCEPTION 'CURRENT_DISPATCHED_PICKUP_REQUIRED';
  END IF;
  -- Managed lock order: NGO, all route sources (claims, leases, listings, donations,
  -- inventory, hubs), vehicle, route, tasks, binding. Same as complete_pickup.
  b := routing_private.lock_route(rid,true);

  SELECT * INTO STRICT r FROM public.pickup_routes WHERE route_id=rid;
  SELECT * INTO STRICT t FROM public.pickup_tasks WHERE claim_id=p_claim;
  SELECT * INTO i FROM routing_private.items WHERE route_id=rid AND task_id=t.task_id;
  SELECT * INTO STRICT c FROM public.donation_claims WHERE claim_id=p_claim;
  SELECT * INTO STRICT le FROM public.claim_leases WHERE claim_id=p_claim;
  SELECT * INTO STRICT l FROM public.listings WHERE listing_id=c.listing_id;

  -- Route authority (same as the route read) on an open, started route.
  IF b.ngo_id IS DISTINCT FROM ngo OR b.closed_at IS NOT NULL OR b.started_at IS NULL
  OR r.ngo_user_id IS DISTINCT FROM ngo OR r.route_status<>'IN_PROGRESS' OR r.vehicle_id IS DISTINCT FROM b.vehicle_id
  OR r.validation_reference IS DISTINCT FROM b.candidate_id::text
  OR NOT EXISTS (SELECT 1 FROM routing_private.candidates cd JOIN routing_private.validations v USING(candidate_id)
                  JOIN routing_private.snapshots sn USING(snapshot_id)
                 WHERE cd.candidate_id=b.candidate_id AND v.candidate_digest=cd.digest AND r.matrix_id=sn.matrix_id::text)
  OR EXISTS (SELECT 1 FROM resolution_private.cases rc WHERE rc.route_id=rid AND rc.status IN ('AWAITING_EVIDENCE','MANUAL_REVIEW')) THEN
    RAISE EXCEPTION 'OWNED_STARTED_ROUTE_REQUIRED';
  END IF;
  -- The route's current, and only, dispatched stop.
  IF i.task_id IS NULL OR i.released_at IS NOT NULL OR i.collected_at IS NOT NULL
  OR i.consumed_at IS NULL OR i.dispatch_xid IS NULL OR i.complete_xid IS NOT NULL
  OR t.task_status<>'DISPATCHED' OR t.ngo_user_id IS DISTINCT FROM ngo
  OR (SELECT count(*) FROM routing_private.items x JOIN public.pickup_tasks y USING(task_id)
       WHERE x.route_id=rid AND y.task_status='DISPATCHED')<>1
  OR EXISTS (SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=rid AND d.task_id=t.task_id)
  OR routing_private.is_detached(rid,t.task_id) THEN
    RAISE EXCEPTION 'CURRENT_DISPATCHED_PICKUP_REQUIRED';
  END IF;
  -- Claim authority: still the NGO's active, unexpired claim; nothing recorded as collected.
  IF c.ngo_user_id IS DISTINCT FROM ngo OR c.claim_status<>'ACTIVE'
  OR le.lease_status<>'ACTIVE' OR le.expires_at<=clock_timestamp()
  OR l.listing_status<>'CLAIMED' OR l.listing_id IS DISTINCT FROM t.listing_id THEN
    RAISE EXCEPTION 'ACTIVE_CLAIM_REQUIRED';
  END IF;
  IF EXISTS (SELECT 1 FROM public.claim_reconciliation_cases WHERE claim_id=p_claim) THEN
    RAISE EXCEPTION 'RECONCILIATION_CASE_EXISTS';
  END IF;
  IF EXISTS (SELECT 1 FROM public.audit_events a WHERE a.claim_id=p_claim AND a.outcome='SUCCESS'
             AND (a.event_type='COMPLETE_PICKUP' OR a.resulting_state IN ('COLLECTED','COMPLETED'))) THEN
    RAISE EXCEPTION 'RECORDED_COLLECTION_EXISTS';
  END IF;
  -- Custody: every source donation is in flight to this claim, hub batch intact.
  obs := routing_private.observe_task(t.task_id);
  IF obs IS NULL OR coalesce(jsonb_array_length(obs->'donations'),0)=0
  OR EXISTS (SELECT 1 FROM jsonb_array_elements(obs->'donations') d WHERE d->>'donation_status' IS DISTINCT FROM 'PICKUP_IN_PROGRESS') THEN
    RAISE EXCEPTION 'SOURCE_CUSTODY_CONFLICT';
  END IF;
  IF l.source_type='HUB_BATCH' AND (
       NOT EXISTS (SELECT 1 FROM public.hub_batch_members WHERE batch_id=l.batch_id AND membership_status='ACTIVE')
    OR EXISTS (SELECT 1 FROM public.hub_batch_members m LEFT JOIN public.hub_inventory hi USING(donation_id)
               WHERE m.batch_id=l.batch_id AND m.membership_status='ACTIVE' AND hi.inventory_status IS DISTINCT FROM 'BATCHED')) THEN
    RAISE EXCEPTION 'BATCH_CUSTODY_CONFLICT';
  END IF;
  -- A real counterpart (donor or hub admin) must exist to answer.
  counterpart := routing_private.coord_counterpart(p_claim);
  IF counterpart IS NULL OR counterpart=ngo OR NOT EXISTS (
       SELECT 1 FROM public.user_profiles u WHERE u.user_id=counterpart
          AND u.role=CASE WHEN l.source_type='DIRECT_DONATION' THEN 'DONOR' ELSE 'HUB_ADMIN' END) THEN
    RAISE EXCEPTION 'SOURCE_PARTICIPANT_REQUIRED';
  END IF;

  -- Open early reconciliation. Nothing is released here.
  UPDATE public.donation_claims SET claim_status='RECONCILIATION_REQUIRED' WHERE claim_id=p_claim;
  UPDATE public.claim_leases SET lease_status='RECONCILIATION_REQUIRED' WHERE claim_id=p_claim;
  INSERT INTO public.claim_reconciliation_cases(claim_id,listing_id,donation_id,source_type,case_status,
    origin,report_reason,reported_by,reported_at)
  VALUES (p_claim,l.listing_id,l.donation_id,l.source_type,'OPEN',
    'NGO_REPORTED_NO_HANDOVER',p_reason,ngo,clock_timestamp())
  RETURNING claim_reconciliation_cases.case_id INTO v_case;
  INSERT INTO public.claim_reconciliation_evidence(request_id,case_id,actor_user_id,handover_confirmed,evidence_round)
  VALUES (p_request,v_case,ngo,false,1);
  decision := routing_private.coord_decide(p_claim,p_request);  -- one statement: AWAITING_COUNTERPART
  UPDATE public.claim_reconciliation_evidence SET response=decision WHERE request_id=p_request;
  UPDATE public.claim_reconciliation_cases SET evidence_version=evidence_version+1 WHERE claim_reconciliation_cases.case_id=v_case;

  INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,request_id,claim_id,lease_id,
    previous_state,requested_state,resulting_state,reason_code,outcome,details)
  VALUES (ngo,'NGO','CLAIM',p_claim,'REPORT_UNSUCCESSFUL_PICKUP',p_request,p_claim,le.lease_id,
    'ACTIVE','RECONCILIATION_REQUIRED','RECONCILIATION_REQUIRED',p_reason,'SUCCESS',
    jsonb_build_object('route_id',rid,'task_id',t.task_id,'case_id',v_case,'source_type',l.source_type,
      'donation_id',l.donation_id,'batch_id',l.batch_id,'released',false,'handover_confirmed',false));
  INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,claim_id,request_id,outcome,details)
  VALUES (ngo,'NGO','CLAIM',p_claim,'CLAIM_RECONCILIATION_EVIDENCE',p_claim,p_request,'SUCCESS',
    jsonb_build_object('handover_confirmed',false,'evidence_round',1,'origin','NGO_REPORTED_NO_HANDOVER'));

  result := jsonb_build_object('contract','geolock.unsuccessful-pickup-report.v1','outcome','REPORTED',
    'claim_id',p_claim,'case_id',v_case,'route_id',rid,'task_id',t.task_id,'reason',p_reason,
    'case_status','OPEN','evidence_round',1,'decision',decision->>'outcome','released',false);
  RETURN resolution_private.save_receipt(actor,p_request,'UNSUCCESSFUL_PICKUP_REPORT',payload,result);
END
$function$;

-- Coordination Authority Contract amendment: the single changed line is marked above.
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
  -- Early mutual no-handover (Option B): only for a case the NGO opened with
 -- report_my_unsuccessful_pickup, and only after both valid statements are NO
 -- (checked above) and every custody/route check above has passed.
 IF le.expires_at>statement_timestamp() AND rc.origin IS DISTINCT FROM 'NGO_REPORTED_NO_HANDOVER' THEN RETURN 'LEASE_NOT_EXPIRED'; END IF;
 END IF;
 RETURN NULL;
END $function$;

-- Additive read fields for the NGO, donor and hub admin reconciliation views.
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
 'origin',rc.origin,'report_reason',rc.report_reason,'reported_at',rc.reported_at,
 'statements',(SELECT coalesce(jsonb_agg(jsonb_build_object('round',e.evidence_round,'participant',CASE WHEN e.actor_user_id=c.ngo_user_id THEN 'NGO' ELSE 'Source' END,'handover_confirmed',e.handover_confirmed,'submitted_at',e.submitted_at) ORDER BY e.evidence_round,e.submitted_at),'[]') FROM public.claim_reconciliation_evidence e JOIN public.donation_claims c ON c.claim_id=p_claim WHERE e.case_id=rc.case_id));
END $function$;

REVOKE ALL ON FUNCTION public.report_my_unsuccessful_pickup(uuid,text,uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION routing_private.guard_reconciliation_report() FROM PUBLIC;
DO $g$ DECLARE r text; BEGIN
  FOREACH r IN ARRAY ARRAY['anon','service_role'] LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname=r) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION public.report_my_unsuccessful_pickup(uuid,text,uuid) FROM %I', r);
    END IF;
  END LOOP;
END $g$;
GRANT EXECUTE ON FUNCTION public.report_my_unsuccessful_pickup(uuid,text,uuid) TO authenticated;

DO $check$
BEGIN
  IF has_function_privilege('anon','public.report_my_unsuccessful_pickup(uuid,text,uuid)','EXECUTE')
  OR NOT has_function_privilege('authenticated','public.report_my_unsuccessful_pickup(uuid,text,uuid)','EXECUTE')
  OR NOT has_function_privilege('authenticated','public.get_my_claim_coordination(uuid)','EXECUTE')
  OR EXISTS (SELECT 1 FROM public.claim_reconciliation_cases WHERE origin IS NOT NULL) THEN
    RAISE EXCEPTION 'EARLY_NO_HANDOVER_POSTCHECK_FAILED';
  END IF;
END $check$;

COMMIT;
