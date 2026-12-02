-- Option B: early mutual no-handover. Disposable copy of the local Start Route E2E DB with
-- every deployed migration applied (see run_early_no_handover_tests.sh). Each test runs in a
-- subtransaction that is rolled back, so tests are independent.
\set ON_ERROR_STOP on
SET client_min_messages=warning;
CREATE TEMP TABLE pass(name text);

-- Run SQL as an authenticated user (or anon). Returns the jsonb result or {"error": msg}.
CREATE FUNCTION pg_temp.as_user(p_user uuid, p_sql text, p_role text DEFAULT 'authenticated') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE res jsonb; BEGIN
 BEGIN
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_user::text,''), true);
  EXECUTE format('SET LOCAL ROLE %I', p_role);
  EXECUTE p_sql INTO res;
  RESET ROLE;
 EXCEPTION WHEN OTHERS THEN res:=jsonb_build_object('error',SQLERRM); RESET ROLE; END;
 PERFORM set_config('request.jwt.claim.sub','',true);
 RETURN res;
END $$;
CREATE FUNCTION pg_temp.report(p_user uuid, p_claim uuid, p_reason text, p_request uuid) RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.as_user(p_user, format('SELECT public.report_my_unsuccessful_pickup(%L,%L,%L)', p_claim, p_reason, p_request)) $$;
CREATE FUNCTION pg_temp.coord(p_user uuid, p_claim uuid) RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.as_user(p_user, format('SELECT public.get_my_claim_coordination(%L)', p_claim)) $$;
-- Counterpart statement with the case's current round/version (as the app sends it).
CREATE FUNCTION pg_temp.answer(p_user uuid, p_claim uuid, p_yes boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE rc public.claim_reconciliation_cases%rowtype; BEGIN
 SELECT * INTO STRICT rc FROM public.claim_reconciliation_cases WHERE claim_id=p_claim;
 RETURN pg_temp.as_user(p_user, format('SELECT public.submit_claim_reconciliation_v2(%L,%L,%s,%s,%L)',
   p_claim, p_yes, rc.evidence_round, rc.evidence_version, gen_random_uuid()));
END $$;

-- Subjects: the current dispatched stop of every started route.
CREATE TEMP TABLE cur AS
 SELECT b.route_id, b.ngo_id, i.task_id, t.claim_id, l.listing_id, l.source_type, l.donation_id, l.batch_id,
        routing_private.coord_counterpart(t.claim_id) AS source_user
   FROM routing_private.bindings b JOIN routing_private.items i USING(route_id)
   JOIN public.pickup_tasks t USING(task_id) JOIN public.listings l USING(listing_id)
  WHERE b.closed_at IS NULL AND t.task_status='DISPATCHED';
CREATE TEMP VIEW direct AS SELECT * FROM cur WHERE source_type='DIRECT_DONATION' ORDER BY route_id LIMIT 1;
CREATE TEMP VIEW hub AS SELECT * FROM cur WHERE source_type='HUB_BATCH' ORDER BY route_id LIMIT 1;
CREATE TEMP TABLE before AS
 SELECT (SELECT md5(string_agg(to_jsonb(c)::text,',' ORDER BY claim_id)) FROM public.donation_claims c) claims,
        (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY lease_id)) FROM public.claim_leases x) leases;

-- R01 report opens early reconciliation and releases nothing
DO $$ DECLARE s record; r jsonb; rc record; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  r:=pg_temp.report(s.ngo_id,s.claim_id,'SOURCE_UNAVAILABLE','00000000-0000-4000-8000-0000000000a1');
  IF r->>'outcome'<>'REPORTED' OR r->>'released'<>'false' OR r->>'decision'<>'AWAITING_COUNTERPART'
  OR r->>'contract'<>'geolock.unsuccessful-pickup-report.v1' THEN RAISE EXCEPTION 'R01 %',r; END IF;
  SELECT * INTO rc FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id;
  IF rc.case_status<>'OPEN' OR rc.origin<>'NGO_REPORTED_NO_HANDOVER' OR rc.report_reason<>'SOURCE_UNAVAILABLE'
  OR rc.reported_by<>s.ngo_id OR rc.evidence_round<>1 OR rc.evidence_version<>2 THEN RAISE EXCEPTION 'R01 case %',to_jsonb(rc); END IF;
  IF (SELECT count(*) FROM public.claim_reconciliation_evidence WHERE case_id=rc.case_id)<>1
  OR (SELECT handover_confirmed FROM public.claim_reconciliation_evidence WHERE case_id=rc.case_id) IS DISTINCT FROM false THEN RAISE EXCEPTION 'R01 evidence'; END IF;
  IF (SELECT claim_status FROM public.donation_claims WHERE claim_id=s.claim_id)<>'RECONCILIATION_REQUIRED'
  OR (SELECT lease_status FROM public.claim_leases WHERE claim_id=s.claim_id)<>'RECONCILIATION_REQUIRED'
  OR (SELECT task_status FROM public.pickup_tasks WHERE task_id=s.task_id)<>'DISPATCHED'
  OR (SELECT listing_status FROM public.listings WHERE listing_id=s.listing_id)<>'CLAIMED'
  OR (SELECT donation_status FROM public.donations WHERE donation_id=s.donation_id)<>'PICKUP_IN_PROGRESS'
  OR (SELECT released_at FROM routing_private.items WHERE route_id=s.route_id AND task_id=s.task_id) IS NOT NULL
  OR EXISTS (SELECT 1 FROM routing_private.deferred_stops WHERE task_id=s.task_id) THEN RAISE EXCEPTION 'R01 something was released'; END IF;
  IF (SELECT count(*) FROM public.audit_events WHERE claim_id=s.claim_id AND request_id='00000000-0000-4000-8000-0000000000a1'
      AND event_type IN ('REPORT_UNSUCCESSFUL_PICKUP','CLAIM_RECONCILIATION_EVIDENCE'))<>2 THEN RAISE EXCEPTION 'R01 audit'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R01 report opens an OPEN case with the NGO''s immutable NO; claim/lease RECONCILIATION_REQUIRED; nothing released; 2 audit events');
END $$;

-- R02 idempotency
DO $$ DECLARE s record; a jsonb; b jsonb; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  a:=pg_temp.report(s.ngo_id,s.claim_id,'ITEMS_NOT_READY','00000000-0000-4000-8000-0000000000a2');
  b:=pg_temp.report(s.ngo_id,s.claim_id,'ITEMS_NOT_READY','00000000-0000-4000-8000-0000000000a2');
  IF a IS DISTINCT FROM b OR a->>'outcome'<>'REPORTED' THEN RAISE EXCEPTION 'R02 replay % %',a,b; END IF;
  b:=pg_temp.report(s.ngo_id,s.claim_id,'OTHER','00000000-0000-4000-8000-0000000000a2');
  IF b->>'error'<>'REQUEST_PAYLOAD_CONFLICT' THEN RAISE EXCEPTION 'R02 conflict %',b; END IF;
  b:=pg_temp.report(s.ngo_id,s.claim_id,'ITEMS_NOT_READY','00000000-0000-4000-8000-0000000000a3');
  IF b->>'error'<>'ACTIVE_CLAIM_REQUIRED' THEN RAISE EXCEPTION 'R02 second report %',b; END IF;
  IF (SELECT count(*) FROM public.claim_reconciliation_evidence e JOIN public.claim_reconciliation_cases c USING(case_id) WHERE c.claim_id=s.claim_id)<>1 THEN RAISE EXCEPTION 'R02 duplicate evidence'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R02 same request replays the same receipt; changed payload REQUEST_PAYLOAD_CONFLICT; a new request cannot report twice');
END $$;

-- R03 refusals (each in its own rolled-back subtransaction)
CREATE FUNCTION pg_temp.expect_refused(label text, p_user uuid, p_claim uuid, p_reason text, change text, want text, p_role text DEFAULT 'authenticated') RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb; BEGIN
 BEGIN
  SET LOCAL session_replication_role=replica;
  IF change IS NOT NULL THEN EXECUTE change; END IF;
  SET LOCAL session_replication_role=origin;
  r:=pg_temp.as_user(p_user, format('SELECT public.report_my_unsuccessful_pickup(%L,%L,%L)',p_claim,p_reason,gen_random_uuid()), p_role);
  IF r->>'error' IS NULL OR r->>'error' NOT LIKE want THEN RAISE EXCEPTION '% -> % (want %)',label,r,want; END IF;
  IF EXISTS (SELECT 1 FROM public.claim_reconciliation_cases WHERE claim_id=p_claim AND origin IS NOT NULL) THEN RAISE EXCEPTION '% opened a case',label; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
END $$;
DO $$ DECLARE s record; o record; BEGIN
 SELECT * INTO STRICT s FROM direct;
 SELECT * INTO STRICT o FROM cur WHERE route_id<>s.route_id ORDER BY route_id LIMIT 1;
 PERFORM pg_temp.expect_refused('another NGO',o.ngo_id,s.claim_id,'OTHER',NULL,'CURRENT_DISPATCHED_PICKUP_REQUIRED');
 PERFORM pg_temp.expect_refused('donor',s.source_user,s.claim_id,'OTHER',NULL,'NGO_ROLE_REQUIRED');
 PERFORM pg_temp.expect_refused('anon role',s.ngo_id,s.claim_id,'OTHER',NULL,'permission denied%','anon');
 PERFORM pg_temp.expect_refused('signed out',NULL,s.claim_id,'OTHER',NULL,'UNAUTHENTICATED');
 PERFORM pg_temp.expect_refused('bad reason',s.ngo_id,s.claim_id,'BORED',NULL,'UNSUCCESSFUL_PICKUP_REASON_REQUIRED');
 PERFORM pg_temp.expect_refused('null reason',s.ngo_id,s.claim_id,NULL,NULL,'UNSUCCESSFUL_PICKUP_REASON_REQUIRED');
 PERFORM pg_temp.expect_refused('unstarted stop',s.ngo_id,s.claim_id,'OTHER',
   format('UPDATE public.pickup_tasks SET task_status=''PLANNED'' WHERE task_id=%L; UPDATE routing_private.items SET consumed_at=NULL, dispatch_xid=NULL WHERE task_id=%L',s.task_id,s.task_id),'CURRENT_DISPATCHED_PICKUP_REQUIRED');
 PERFORM pg_temp.expect_refused('collected stop',s.ngo_id,s.claim_id,'OTHER',
   format('UPDATE public.pickup_tasks SET task_status=''COLLECTED'' WHERE task_id=%L; UPDATE routing_private.items SET collected_at=clock_timestamp() WHERE task_id=%L',s.task_id,s.task_id),'CURRENT_DISPATCHED_PICKUP_REQUIRED');
 PERFORM pg_temp.expect_refused('expired lease',s.ngo_id,s.claim_id,'OTHER',
   format('UPDATE public.claim_leases SET expires_at=clock_timestamp()-interval ''1 minute'' WHERE claim_id=%L',s.claim_id),'ACTIVE_CLAIM_REQUIRED');
 PERFORM pg_temp.expect_refused('claim already in reconciliation',s.ngo_id,s.claim_id,'OTHER',
   format('UPDATE public.donation_claims SET claim_status=''RECONCILIATION_REQUIRED'' WHERE claim_id=%L',s.claim_id),'ACTIVE_CLAIM_REQUIRED');
 PERFORM pg_temp.expect_refused('existing expiry case',s.ngo_id,s.claim_id,'OTHER',
   format('INSERT INTO public.claim_reconciliation_cases(claim_id,listing_id,donation_id,source_type) VALUES(%L,%L,%L,%L)',s.claim_id,s.listing_id,s.donation_id,s.source_type),'RECONCILIATION_CASE_EXISTS');
 PERFORM pg_temp.expect_refused('recorded completion',s.ngo_id,s.claim_id,'OTHER',
   format('INSERT INTO public.audit_events(actor_role,entity_type,entity_id,event_type,claim_id,outcome,details) VALUES(''NGO'',''CLAIM'',%L,''COMPLETE_PICKUP'',%L,''SUCCESS'',''{}'')',s.claim_id,s.claim_id),'RECORDED_COLLECTION_EXISTS');
 PERFORM pg_temp.expect_refused('donation not in flight',s.ngo_id,s.claim_id,'OTHER',
   format('UPDATE public.donations SET donation_status=''COLLECTED'' WHERE donation_id=%L',s.donation_id),'SOURCE_CUSTODY_CONFLICT');
 PERFORM pg_temp.expect_refused('route closed',s.ngo_id,s.claim_id,'OTHER',
   format('UPDATE routing_private.bindings SET closed_at=clock_timestamp() WHERE route_id=%L',s.route_id),'OWNED_STARTED_ROUTE_REQUIRED');
 PERFORM pg_temp.expect_refused('route not in progress',s.ngo_id,s.claim_id,'OTHER',
   format('UPDATE public.pickup_routes SET route_status=''AUTHORISED'' WHERE route_id=%L',s.route_id),'OWNED_STARTED_ROUTE_REQUIRED');
 PERFORM pg_temp.expect_refused('unknown claim',s.ngo_id,'00000000-0000-4000-8000-00000000dead','OTHER',NULL,'CURRENT_DISPATCHED_PICKUP_REQUIRED');
 INSERT INTO pass VALUES ('R03 16 refusals: other NGO, donor, anon, signed out, bad/null reason, unstarted, collected, expired lease, claim in reconciliation, existing case, recorded completion, custody conflict, closed/not-started route, unknown claim');
END $$;

-- R04 hub batch: hub admin agrees nothing was handed over -> released before lease expiry,
-- batch custody restored, depot checkpoint then required
DO $$ DECLARE s record; r jsonb; e jsonb; BEGIN
 SELECT * INTO STRICT s FROM hub;
 BEGIN
  r:=pg_temp.report(s.ngo_id,s.claim_id,'HANDOVER_REFUSED',gen_random_uuid());
  IF r->>'outcome'<>'REPORTED' THEN RAISE EXCEPTION 'R04 report %',r; END IF;
  e:=pg_temp.as_user(s.ngo_id, format('SELECT to_jsonb(routing_private.coord_checkpoint_required(%L))',s.route_id));
  r:=pg_temp.answer(s.source_user,s.claim_id,false);
  IF r->>'outcome'<>'SUCCESS' OR r->>'claim_status'<>'RELEASED' OR r->>'reason_code'<>'RECONCILED_STARTED_NO_HANDOVER' THEN RAISE EXCEPTION 'R04 answer %',r; END IF;
  IF (SELECT lease_status FROM public.claim_leases WHERE claim_id=s.claim_id)<>'RELEASED'
  OR (SELECT expires_at FROM public.claim_leases WHERE claim_id=s.claim_id)<=clock_timestamp() THEN RAISE EXCEPTION 'R04 not early'; END IF;
  IF (SELECT task_status FROM public.pickup_tasks WHERE task_id=s.task_id)<>'STALE'
  OR (SELECT released_at FROM routing_private.items WHERE route_id=s.route_id AND task_id=s.task_id) IS NULL
  OR (SELECT status FROM routing_private.deferred_stops WHERE route_id=s.route_id AND task_id=s.task_id)<>'RESOLVED_UNCOLLECTED'
  OR (SELECT case_status FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id)<>'RESOLVED_RELEASED' THEN RAISE EXCEPTION 'R04 route state'; END IF;
  IF EXISTS (SELECT 1 FROM public.hub_batch_members m JOIN public.donations d USING(donation_id) WHERE m.batch_id=s.batch_id AND m.membership_status='ACTIVE' AND d.donation_status<>'BATCHED')
  OR EXISTS (SELECT 1 FROM public.hub_batch_members m JOIN public.hub_inventory hi USING(donation_id) WHERE m.batch_id=s.batch_id AND m.membership_status='ACTIVE' AND hi.inventory_status<>'BATCHED')
  OR (SELECT batch_status FROM public.hub_batches WHERE batch_id=s.batch_id)<>'PUBLISHED'
  OR (SELECT listing_status FROM public.listings WHERE listing_id=s.listing_id) NOT IN ('AVAILABLE','CLOSED') THEN RAISE EXCEPTION 'R04 batch custody'; END IF;
  IF NOT routing_private.coord_checkpoint_required(s.route_id) THEN RAISE EXCEPTION 'R04 checkpoint not required'; END IF;
  r:=pg_temp.as_user(s.ngo_id, format('SELECT jsonb_build_object(''x'',routing_private.check_remaining(%L,%L,clock_timestamp())::text)',s.route_id,s.task_id),'postgres');
  IF r->>'error'<>'VEHICLE_AT_DEPOT_CHECKPOINT_REQUIRED' THEN RAISE EXCEPTION 'R04 dispatch not blocked %',r; END IF;
  r:=pg_temp.as_user(s.ngo_id, format('SELECT public.confirm_my_route_depot_checkpoint(%L,true,%L)',s.route_id,gen_random_uuid()));
  IF r->>'checkpoint_confirmed'<>'true' THEN RAISE EXCEPTION 'R04 checkpoint %',r; END IF;
  IF routing_private.coord_checkpoint_required(s.route_id) THEN RAISE EXCEPTION 'R04 checkpoint still required'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R04 hub batch: report + hub admin NO releases before lease expiry; donations and inventory BATCHED, batch PUBLISHED; item released; depot checkpoint required, then confirmed');
END $$;

-- R05 direct donation: donor NO releases early; donation AVAILABLE
DO $$ DECLARE s record; r jsonb; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.report(s.ngo_id,s.claim_id,'SOURCE_UNAVAILABLE',gen_random_uuid());
  r:=pg_temp.answer(s.source_user,s.claim_id,false);
  IF r->>'claim_status'<>'RELEASED' OR (SELECT donation_status FROM public.donations WHERE donation_id=s.donation_id)<>'AVAILABLE'
  OR NOT routing_private.coord_checkpoint_required(s.route_id) THEN RAISE EXCEPTION 'R05 %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R05 household: report + donor NO releases early; donation AVAILABLE; checkpoint required');
END $$;

-- R06 counterpart says handed over -> MANUAL_REVIEW, nothing released; joint re-review with
-- both NO later releases (origin persists); both YES collects
DO $$ DECLARE s record; r jsonb; rc record; BEGIN
 SELECT * INTO STRICT s FROM hub;
 BEGIN
  PERFORM pg_temp.report(s.ngo_id,s.claim_id,'ITEMS_NOT_READY',gen_random_uuid());
  r:=pg_temp.answer(s.source_user,s.claim_id,true);
  IF r->>'outcome'<>'RECONCILIATION_REQUIRED' OR r->>'reason_code'<>'PARTY_EVIDENCE_CONFLICT' THEN RAISE EXCEPTION 'R06 conflict %',r; END IF;
  IF (SELECT case_status FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id)<>'MANUAL_REVIEW'
  OR (SELECT task_status FROM public.pickup_tasks WHERE task_id=s.task_id)<>'DISPATCHED'
  OR (SELECT claim_status FROM public.donation_claims WHERE claim_id=s.claim_id)<>'RECONCILIATION_REQUIRED' THEN RAISE EXCEPTION 'R06 released on conflict'; END IF;
  -- joint review: NGO requests, hub accepts, new round
  SELECT * INTO rc FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id;
  r:=pg_temp.as_user(s.ngo_id, format('SELECT public.review_my_claim_reconciliation(%L,''REQUEST'',%s,%L)',s.claim_id,rc.evidence_version,gen_random_uuid()));
  SELECT * INTO rc FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id;
  r:=pg_temp.as_user(s.source_user, format('SELECT public.review_my_claim_reconciliation(%L,''ACCEPT'',%s,%L)',s.claim_id,rc.evidence_version,gen_random_uuid()));
  IF r->>'outcome'<>'SUCCESS' THEN RAISE EXCEPTION 'R06 review %',r; END IF;
  r:=pg_temp.answer(s.ngo_id,s.claim_id,false);
  r:=pg_temp.answer(s.source_user,s.claim_id,false);
  IF r->>'claim_status'<>'RELEASED' THEN RAISE EXCEPTION 'R06 round 2 %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 BEGIN
  PERFORM pg_temp.report(s.ngo_id,s.claim_id,'ITEMS_NOT_READY',gen_random_uuid());
  r:=pg_temp.answer(s.source_user,s.claim_id,true);
  SELECT * INTO rc FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id;
  PERFORM pg_temp.as_user(s.source_user, format('SELECT public.review_my_claim_reconciliation(%L,''REQUEST'',%s,%L)',s.claim_id,rc.evidence_version,gen_random_uuid()));
  SELECT * INTO rc FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id;
  PERFORM pg_temp.as_user(s.ngo_id, format('SELECT public.review_my_claim_reconciliation(%L,''ACCEPT'',%s,%L)',s.claim_id,rc.evidence_version,gen_random_uuid()));
  PERFORM pg_temp.answer(s.source_user,s.claim_id,true);
  r:=pg_temp.answer(s.ngo_id,s.claim_id,true);
  IF r->>'claim_status'<>'COMPLETED' OR (SELECT batch_status FROM public.hub_batches WHERE batch_id=s.batch_id)<>'COLLECTED' THEN RAISE EXCEPTION 'R06 both yes %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R06 hub says handed over: MANUAL_REVIEW, nothing released; joint re-review then both NO releases, or both YES collects');
END $$;

-- R07 amendment is narrow: an ordinary (non-reported) case still needs lease expiry
DO $$ DECLARE s record; r jsonb; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  SET LOCAL session_replication_role=replica;
  UPDATE public.donation_claims SET claim_status='RECONCILIATION_REQUIRED' WHERE claim_id=s.claim_id;
  UPDATE public.claim_leases SET lease_status='RECONCILIATION_REQUIRED' WHERE claim_id=s.claim_id;
  INSERT INTO public.claim_reconciliation_cases(claim_id,listing_id,donation_id,source_type) VALUES(s.claim_id,s.listing_id,s.donation_id,s.source_type);
  SET LOCAL session_replication_role=origin;
  PERFORM pg_temp.answer(s.ngo_id,s.claim_id,false);
  r:=pg_temp.answer(s.source_user,s.claim_id,false);
  IF r->>'reason_code'<>'LEASE_NOT_EXPIRED' OR (SELECT claim_status FROM public.donation_claims WHERE claim_id=s.claim_id)<>'RECONCILIATION_REQUIRED' THEN RAISE EXCEPTION 'R07 %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R07 non-reported case: two NO before expiry still LEASE_NOT_EXPIRED (amendment limited to NGO reports)');
END $$;

-- R08 report alone never releases, even after lease expiry; the expiry job skips it
DO $$ DECLARE s record; n int; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.report(s.ngo_id,s.claim_id,'SOURCE_UNAVAILABLE',gen_random_uuid());
  SET LOCAL session_replication_role=replica;
  UPDATE public.claim_leases SET expires_at=clock_timestamp()-interval '1 minute' WHERE claim_id=s.claim_id;
  SET LOCAL session_replication_role=origin;
  n:=public.recover_expired_claims(1000);
  IF (SELECT claim_status FROM public.donation_claims WHERE claim_id=s.claim_id)<>'RECONCILIATION_REQUIRED'
  OR (SELECT case_status FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id)<>'OPEN'
  OR (SELECT task_status FROM public.pickup_tasks WHERE task_id=s.task_id)<>'DISPATCHED' THEN RAISE EXCEPTION 'R08 changed'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R08 NGO report alone never releases; the lease-expiry job skips the reported claim');
END $$;

-- R09 after a report: complete_pickup refused, next dispatch blocked, checkpoint refused
DO $$ DECLARE s record; r jsonb; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.report(s.ngo_id,s.claim_id,'SOURCE_UNAVAILABLE',gen_random_uuid());
  r:=pg_temp.as_user(s.ngo_id, format('SELECT jsonb_build_object(''x'',public.complete_pickup(%L,true)::text)',s.claim_id));
  IF r->>'error' IS DISTINCT FROM 'NOT_ACTIVE_CLAIM_HOLDER' THEN RAISE EXCEPTION 'R09 completed %',r; END IF;
  r:=pg_temp.as_user(s.ngo_id, format('SELECT jsonb_build_object(''x'',routing_private.check_remaining(%L,%L,clock_timestamp())::text)',s.route_id,s.task_id),'postgres');
  IF r->>'error'<>'PREVIOUS_PICKUP_UNRESOLVED' THEN RAISE EXCEPTION 'R09 dispatch %',r; END IF;
  r:=pg_temp.as_user(s.ngo_id, format('SELECT public.confirm_my_route_depot_checkpoint(%L,true,%L)',s.route_id,gen_random_uuid()));
  IF r->>'error'<>'VEHICLE_CHECKPOINT_NOT_AUTHORIZED' THEN RAISE EXCEPTION 'R09 checkpoint %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R09 after a report: complete_pickup refused, next dispatch PREVIOUS_PICKUP_UNRESOLVED, checkpoint refused while DISPATCHED');
END $$;

-- R10 evidence and report are immutable
DO $$ DECLARE s record; ok boolean; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.report(s.ngo_id,s.claim_id,'SOURCE_UNAVAILABLE',gen_random_uuid());
  BEGIN UPDATE public.claim_reconciliation_cases SET report_reason='OTHER' WHERE claim_id=s.claim_id; ok:=true;
  EXCEPTION WHEN raise_exception THEN ok:=SQLERRM<>'UNSUCCESSFUL_PICKUP_REPORT_IMMUTABLE'; END;
  IF ok THEN RAISE EXCEPTION 'R10 report mutable'; END IF;
  BEGIN UPDATE public.claim_reconciliation_cases SET origin=NULL,report_reason=NULL,reported_by=NULL,reported_at=NULL WHERE claim_id=s.claim_id; ok:=true;
  EXCEPTION WHEN raise_exception THEN ok:=false; END;
  IF ok THEN RAISE EXCEPTION 'R10 origin removable'; END IF;
  BEGIN UPDATE public.claim_reconciliation_evidence SET handover_confirmed=true WHERE case_id=(SELECT case_id FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id); ok:=true;
  EXCEPTION WHEN raise_exception THEN ok:=SQLERRM<>'CLAIM_EVIDENCE_IMMUTABLE'; END;
  IF ok THEN RAISE EXCEPTION 'R10 evidence mutable'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R10 report fields and the NGO statement are immutable');
END $$;

-- R11 coordination read shows the report to NGO and counterpart only
DO $$ DECLARE s record; o record; r jsonb; BEGIN
 SELECT * INTO STRICT s FROM hub;
 SELECT * INTO STRICT o FROM cur WHERE route_id<>s.route_id ORDER BY route_id LIMIT 1;
 BEGIN
  PERFORM pg_temp.report(s.ngo_id,s.claim_id,'HANDOVER_REFUSED',gen_random_uuid());
  r:=pg_temp.coord(s.source_user,s.claim_id);
  IF r->>'origin'<>'NGO_REPORTED_NO_HANDOVER' OR r->>'report_reason'<>'HANDOVER_REFUSED' OR r->>'can_submit'<>'true'
  OR r->>'blocker'<>'AWAITING_COUNTERPART' OR jsonb_array_length(r->'statements')<>1 THEN RAISE EXCEPTION 'R11 hub %',r; END IF;
  r:=pg_temp.coord(s.ngo_id,s.claim_id);
  IF r->>'report_reason'<>'HANDOVER_REFUSED' OR r->>'can_submit'<>'false' THEN RAISE EXCEPTION 'R11 ngo %',r; END IF;
  r:=pg_temp.coord(o.ngo_id,s.claim_id);
  IF r->>'error'<>'RECONCILIATION_PARTICIPANT_ONLY' THEN RAISE EXCEPTION 'R11 other %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R11 coordination read shows origin/reason to the NGO and hub admin; hub can answer, NGO cannot answer twice; others refused');
END $$;

-- R12 per-claim isolation: one report touches no other claim, lease, route or case
DO $$ DECLARE s record; c0 text; l0 text; c1 text; l1 text; BEGIN
 SELECT * INTO STRICT s FROM hub;
 BEGIN
  SELECT md5(string_agg(to_jsonb(c)::text,',' ORDER BY claim_id)) INTO c0 FROM public.donation_claims c WHERE claim_id<>s.claim_id;
  SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY lease_id)) INTO l0 FROM public.claim_leases x WHERE claim_id<>s.claim_id;
  PERFORM pg_temp.report(s.ngo_id,s.claim_id,'OTHER',gen_random_uuid());
  SELECT md5(string_agg(to_jsonb(c)::text,',' ORDER BY claim_id)) INTO c1 FROM public.donation_claims c WHERE claim_id<>s.claim_id;
  SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY lease_id)) INTO l1 FROM public.claim_leases x WHERE claim_id<>s.claim_id;
  IF c0<>c1 OR l0<>l1 OR (SELECT count(*) FROM public.claim_reconciliation_cases WHERE origin IS NOT NULL)<>1 THEN RAISE EXCEPTION 'R12'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R12 per-claim: a report changes no other claim, lease or case');
END $$;

-- R13 grants
DO $$ BEGIN
 IF has_function_privilege('anon','public.report_my_unsuccessful_pickup(uuid,text,uuid)','EXECUTE')
 OR has_function_privilege('service_role','public.report_my_unsuccessful_pickup(uuid,text,uuid)','EXECUTE')
 OR NOT has_function_privilege('authenticated','public.report_my_unsuccessful_pickup(uuid,text,uuid)','EXECUTE')
 OR has_function_privilege('authenticated','routing_private.guard_reconciliation_report()','EXECUTE') THEN RAISE EXCEPTION 'R13'; END IF;
 INSERT INTO pass VALUES ('R13 report RPC executable by authenticated only');
END $$;


-- R15 the existing app surfaces pick the report up: route stop needs reconciliation and can no
-- longer be completed; the hub admin's listing shows the open case
DO $$ DECLARE s record; r jsonb; st jsonb; BEGIN
 SELECT * INTO STRICT s FROM hub;
 BEGIN
  PERFORM pg_temp.report(s.ngo_id,s.claim_id,'SOURCE_UNAVAILABLE',gen_random_uuid());
  r:=pg_temp.as_user(s.ngo_id, format('SELECT public.get_my_authorized_route(%L)',s.route_id));
  SELECT x INTO st FROM jsonb_array_elements(r->'stops') x WHERE x->>'task_id'=s.task_id::text;
  IF st->>'needs_reconciliation'<>'true' OR st->>'can_complete'<>'false' OR st->>'task_status'<>'DISPATCHED' THEN RAISE EXCEPTION 'R15 route %',st; END IF;
  r:=pg_temp.as_user(s.source_user, format('SELECT jsonb_agg(x) FROM public.get_my_hub_listings(%L) x',(SELECT hub_id FROM public.hub_batches WHERE batch_id=s.batch_id)));
  IF jsonb_typeof(r)<>'array' OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(r) x WHERE x->>'batch_id'=s.batch_id::text AND x->>'case_status'='OPEN') THEN RAISE EXCEPTION 'R15 hub listing %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('R15 route stop shows needs_reconciliation and can_complete=false; hub admin listing shows the OPEN case (existing answer UI appears)');
END $$;

-- R14 everything rolled back: claims and leases identical to the start
DO $$ BEGIN
 IF (SELECT claims FROM before)<>(SELECT md5(string_agg(to_jsonb(c)::text,',' ORDER BY claim_id)) FROM public.donation_claims c)
 OR (SELECT leases FROM before)<>(SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY lease_id)) FROM public.claim_leases x) THEN RAISE EXCEPTION 'R14'; END IF;
 INSERT INTO pass VALUES ('R14 fixture unchanged after the suite (all tests isolated)');
END $$;

SELECT 'PASS '||name FROM pass;
