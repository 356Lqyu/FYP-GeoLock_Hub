-- Post-completion handover acknowledgement (simplified Task B). Disposable copy of the local
-- Start Route E2E DB with every NEW KLSEL migration applied, then this migration. Each test
-- runs in a subtransaction that is rolled back, so tests are independent.
\set ON_ERROR_STOP on
SET client_min_messages=warning;
CREATE TEMP TABLE pass(name text);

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
CREATE FUNCTION pg_temp.ack(p_user uuid, p_claim uuid, p_yes boolean, p_reason text, p_req uuid) RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.as_user(p_user, format('SELECT public.acknowledge_my_handover(%L,%L,%L,%L)', p_claim, p_yes, p_reason, p_req)) $$;
CREATE FUNCTION pg_temp.respond(p_user uuid, p_claim uuid, p_collected boolean, p_note text, p_req uuid) RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.as_user(p_user, format('SELECT public.respond_to_my_handover_dispute(%L,%L,%L,%L)', p_claim, p_collected, p_note, p_req)) $$;
CREATE FUNCTION pg_temp.list(p_user uuid, p_role text, p_hub uuid, p_subject uuid) RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.as_user(p_user, format('SELECT public.get_my_handover_acknowledgements(%L,%L,%L)', p_role, p_hub, p_subject)) $$;
-- Each test runs inside ONE client statement, so statement_timestamp() is fixed while
-- clock_timestamp() records move ahead of it, and the feed hides events "from the future".
-- settle() moves this statement's new timestamps to just before it (test-only, replica role).
CREATE FUNCTION pg_temp.settle() RETURNS void LANGUAGE plpgsql AS $$ BEGIN
 SET LOCAL session_replication_role=replica;
 UPDATE public.donation_claims SET closed_at=statement_timestamp()-interval '1 second' WHERE closed_at>=statement_timestamp()-interval '1 second';
 UPDATE public.handover_acknowledgements SET submitted_at=statement_timestamp()-interval '1 second' WHERE submitted_at>=statement_timestamp()-interval '1 second';
 UPDATE public.handover_acknowledgements SET ngo_responded_at=statement_timestamp()-interval '1 second' WHERE ngo_responded_at>=statement_timestamp()-interval '1 second';
 SET LOCAL session_replication_role=origin;
END $$;
CREATE FUNCTION pg_temp.complete(p_ngo uuid, p_claim uuid) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; BEGIN
 r:=pg_temp.as_user(p_ngo, format('SELECT jsonb_build_object(''ok'',public.complete_pickup(%L,true)::text)', p_claim));
 PERFORM pg_temp.settle(); RETURN r;
END $$;
CREATE FUNCTION pg_temp.feed(p_user uuid, p_role text, p_hub uuid) RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.settle();
 SELECT pg_temp.as_user(p_user, format('SELECT coalesce(jsonb_agg(f),''[]'') FROM public.get_my_notification_feed(%L,%L,100) f', p_role, p_hub)) $$;
CREATE FUNCTION pg_temp.hubact(p_user uuid, p_hub uuid) RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.settle();
 SELECT pg_temp.as_user(p_user, format('SELECT coalesce(jsonb_agg(x),''[]'') FROM public.get_my_hub_activity(%L,200) x', p_hub)) $$;
CREATE FUNCTION pg_temp.status(p_claim uuid) RETURNS text LANGUAGE sql AS $$
 SELECT status || coalesce('/' || dispute_state, '') FROM handover_private.subjects() WHERE claim_id = p_claim $$;
-- Everything that is custody or routing state.
CREATE FUNCTION pg_temp.custody() RETURNS text LANGUAGE sql AS $$
 SELECT md5(concat_ws('|',
  (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY x.donation_id)) FROM public.donations x),
  (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY x.listing_id)) FROM public.listings x),
  (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY x.donation_id,x.hub_id)) FROM public.hub_inventory x),
  (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY x.batch_id)) FROM public.hub_batches x),
  (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY x.claim_id)) FROM public.donation_claims x),
  (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY x.lease_id)) FROM public.claim_leases x),
  (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY x.task_id)) FROM public.pickup_tasks x),
  (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY x.route_id,x.task_id)) FROM routing_private.items x),
  (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY x.route_id)) FROM routing_private.bindings x),
  (SELECT md5(string_agg(to_jsonb(x)::text,',' ORDER BY x.route_id)) FROM public.pickup_routes x),
  (SELECT md5(coalesce(string_agg(to_jsonb(x)::text,',' ORDER BY x.route_id,x.task_id),'')) FROM routing_private.deferred_stops x),
  (SELECT md5(coalesce(string_agg(to_jsonb(x)::text,',' ORDER BY x.route_id,x.task_id),'')) FROM public.pickup_route_stops x),
  (SELECT md5(coalesce(string_agg(to_jsonb(x)::text,',' ORDER BY x.claim_id),'')) FROM public.claim_reconciliation_cases x))) $$;
CREATE FUNCTION pg_temp.has_event(p_feed jsonb, p_type text, p_needs boolean DEFAULT NULL) RETURNS boolean LANGUAGE sql AS $$
 SELECT EXISTS (SELECT 1 FROM jsonb_array_elements(p_feed) e WHERE e->>'event_type' = p_type
   AND (p_needs IS NULL OR (e->>'needs_action')::boolean = p_needs)) $$;

-- Subjects: every currently DISPATCHED stop, completed by its NGO inside each test.
CREATE TEMP TABLE cur AS
 SELECT b.route_id, b.ngo_id, t.task_id, t.claim_id, l.listing_id, l.source_type, l.donation_id, l.batch_id,
        hb.hub_id, coalesce(d.donor_user_id, h.admin_user_id) AS source_user
   FROM routing_private.bindings b JOIN routing_private.items i USING(route_id)
   JOIN public.pickup_tasks t USING(task_id) JOIN public.listings l USING(listing_id)
   LEFT JOIN public.donations d ON d.donation_id=l.donation_id
   LEFT JOIN public.hub_batches hb ON hb.batch_id=l.batch_id
   LEFT JOIN public.community_hubs h ON h.hub_id=hb.hub_id
  WHERE b.closed_at IS NULL AND t.task_status='DISPATCHED';
CREATE TEMP VIEW direct AS SELECT * FROM cur WHERE source_type='DIRECT_DONATION' ORDER BY route_id LIMIT 1;
CREATE TEMP VIEW hubs AS SELECT *, row_number() OVER (ORDER BY route_id) AS n FROM cur WHERE source_type='HUB_BATCH';
-- An older pickup completed before activation (fixture history).
CREATE TEMP VIEW old_done AS
 SELECT c.claim_id, d.donor_user_id FROM public.donation_claims c JOIN public.listings l USING(listing_id)
 JOIN public.donations d ON d.donation_id=l.donation_id WHERE c.claim_status='COMPLETED' LIMIT 1;
-- A donor whose donation is a member of a hub batch (never a counterpart).
CREATE TEMP VIEW member_donor AS
 SELECT d.donor_user_id FROM public.hub_batch_members m JOIN public.donations d USING(donation_id)
 WHERE m.batch_id=(SELECT batch_id FROM hubs WHERE n=1) AND m.membership_status='ACTIVE' LIMIT 1;
CREATE TEMP TABLE fixture AS SELECT pg_temp.custody() AS h,
 (SELECT md5(coalesce(string_agg(to_jsonb(a)::text,','),'')) FROM public.handover_acknowledgements a) AS acks;
DO $$ BEGIN
 IF (SELECT count(*) FROM direct)<>1 OR (SELECT count(*) FROM hubs)<2 OR (SELECT count(*) FROM old_done)<>1
 OR (SELECT count(*) FROM member_donor)<>1 THEN RAISE EXCEPTION 'fixture shape unexpected'; END IF;
END $$;

-- B01 Complete pickup is unchanged and only DERIVES a request; nothing is written for it
DO $$ DECLARE s record; r jsonb; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  r:=pg_temp.complete(s.ngo_id,s.claim_id);
  IF r ? 'error' THEN RAISE EXCEPTION 'B01 complete %',r; END IF;
  IF (SELECT claim_status FROM public.donation_claims WHERE claim_id=s.claim_id)<>'COMPLETED'
  OR (SELECT lease_status FROM public.claim_leases WHERE claim_id=s.claim_id)<>'COMPLETED'
  OR (SELECT task_status FROM public.pickup_tasks WHERE task_id=s.task_id)<>'COLLECTED'
  OR (SELECT donation_status FROM public.donations WHERE donation_id=s.donation_id)<>'COLLECTED'
  OR (SELECT listing_status FROM public.listings WHERE listing_id=s.listing_id)<>'CLOSED'
  OR (SELECT collected_at FROM routing_private.items WHERE route_id=s.route_id AND task_id=s.task_id) IS NULL THEN
    RAISE EXCEPTION 'B01 completion differs'; END IF;
  IF pg_temp.status(s.claim_id)<>'AWAITING_CONFIRMATION'
  OR (SELECT deadline-completed_at FROM handover_private.subjects() WHERE claim_id=s.claim_id)<>interval '24 hours'
  OR EXISTS (SELECT 1 FROM public.handover_acknowledgements) THEN RAISE EXCEPTION 'B01 status %',pg_temp.status(s.claim_id); END IF;
  r:=pg_temp.feed(s.source_user,'DONOR',NULL);
  IF NOT pg_temp.has_event(r,'HANDOVER_CONFIRMATION_REQUESTED',true) THEN RAISE EXCEPTION 'B01 donor not asked %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('B01 complete_pickup unchanged (claim/lease COMPLETED, task/donation COLLECTED, listing CLOSED, route item collected); request derived, 24 h deadline, donor notified (needs action)');
END $$;

-- B02 donor YES -> CONFIRMED; immutable evidence, audit, NGO notified; custody untouched
DO $$ DECLARE s record; r jsonb; before text; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  before:=pg_temp.custody();
  r:=pg_temp.ack(s.source_user,s.claim_id,true,NULL,'00000000-0000-4000-8000-0000000000b2');
  IF r->>'outcome'<>'CONFIRMED' OR r->>'custody_changed'<>'false' OR r->>'contract'<>'geolock.handover-acknowledgement.v1'
  OR r->>'reference' NOT LIKE 'DN-%' THEN RAISE EXCEPTION 'B02 %',r; END IF;
  IF pg_temp.status(s.claim_id)<>'CONFIRMED' OR pg_temp.custody()<>before THEN RAISE EXCEPTION 'B02 state'; END IF;
  IF (SELECT count(*) FROM public.audit_events WHERE claim_id=s.claim_id AND event_type='HANDOVER_ACKNOWLEDGED'
      AND actor_user_id=s.source_user AND actor_role='DONOR' AND outcome='SUCCESS')<>1 THEN RAISE EXCEPTION 'B02 audit'; END IF;
  IF NOT pg_temp.has_event(pg_temp.feed(s.ngo_id,'NGO',NULL),'HANDOVER_CONFIRMED') THEN RAISE EXCEPTION 'B02 NGO feed'; END IF;
  IF NOT pg_temp.has_event(pg_temp.feed(s.source_user,'DONOR',NULL),'HANDOVER_CONFIRMATION_REQUESTED',false) THEN RAISE EXCEPTION 'B02 donor action cleared'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('B02 donor YES -> CONFIRMED; audit HANDOVER_ACKNOWLEDGED; NGO notified; donor request no longer needs action; custody and routing unchanged');
END $$;

-- B03 donor NO -> DISPUTED; NGO notified with needs_action; custody untouched
DO $$ DECLARE s record; r jsonb; before text; f jsonb; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  before:=pg_temp.custody();
  r:=pg_temp.ack(s.source_user,s.claim_id,false,'NGO_DID_NOT_ARRIVE',gen_random_uuid());
  IF r->>'outcome'<>'DISPUTED' OR r->>'custody_changed'<>'false' THEN RAISE EXCEPTION 'B03 %',r; END IF;
  IF pg_temp.status(s.claim_id)<>'DISPUTED/AWAITING_NGO' OR pg_temp.custody()<>before THEN RAISE EXCEPTION 'B03 state %',pg_temp.status(s.claim_id); END IF;
  IF (SELECT donation_status FROM public.donations WHERE donation_id=s.donation_id)<>'COLLECTED'
  OR (SELECT listing_status FROM public.listings WHERE listing_id=s.listing_id)<>'CLOSED' THEN RAISE EXCEPTION 'B03 stock reopened'; END IF;
  f:=pg_temp.feed(s.ngo_id,'NGO',NULL);
  IF NOT pg_temp.has_event(f,'HANDOVER_DISPUTED',true)
  OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(f) e WHERE e->>'event_type'='HANDOVER_DISPUTED'
       AND e->>'message' LIKE '%NGO did not arrive%' AND e->>'target_type'='claim' AND e->>'target_id'=s.claim_id::text) THEN
    RAISE EXCEPTION 'B03 NGO feed %',f; END IF;
  IF (SELECT count(*) FROM public.audit_events WHERE claim_id=s.claim_id AND event_type='HANDOVER_DISPUTED' AND reason_code='NGO_DID_NOT_ARRIVE')<>1 THEN RAISE EXCEPTION 'B03 audit'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('B03 donor NO -> DISPUTED (awaiting NGO); NGO notified with reason, needs action, opens the claim; donation stays COLLECTED, listing CLOSED; audit HANDOVER_DISPUTED');
END $$;

-- B04 NGO responds once (maintains / withdraws); counterpart notified; custody untouched
DO $$ DECLARE s record; r jsonb; r2 jsonb; before text; req uuid:='00000000-0000-4000-8000-0000000000b4'; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  PERFORM pg_temp.ack(s.source_user,s.claim_id,false,'ITEMS_STILL_HERE',gen_random_uuid());
  before:=pg_temp.custody();
  r:=pg_temp.respond(s.ngo_id,s.claim_id,true,'Driver has a photo of the handover.',req);
  IF r->>'outcome'<>'NGO_MAINTAINS' OR r->>'custody_changed'<>'false' THEN RAISE EXCEPTION 'B04 %',r; END IF;
  r2:=pg_temp.respond(s.ngo_id,s.claim_id,true,'Driver has a photo of the handover.',req);
  IF r2 IS DISTINCT FROM r THEN RAISE EXCEPTION 'B04 replay % %',r,r2; END IF;
  r2:=pg_temp.respond(s.ngo_id,s.claim_id,false,NULL,gen_random_uuid());
  IF r2->>'error'<>'HANDOVER_DISPUTE_ALREADY_ANSWERED' THEN RAISE EXCEPTION 'B04 second %',r2; END IF;
  IF pg_temp.status(s.claim_id)<>'DISPUTED/NGO_MAINTAINS' OR pg_temp.custody()<>before THEN RAISE EXCEPTION 'B04 state'; END IF;
  IF NOT pg_temp.has_event(pg_temp.feed(s.source_user,'DONOR',NULL),'HANDOVER_DISPUTE_RESPONSE') THEN RAISE EXCEPTION 'B04 donor feed'; END IF;
  IF pg_temp.has_event(pg_temp.feed(s.ngo_id,'NGO',NULL),'HANDOVER_DISPUTED',true) THEN RAISE EXCEPTION 'B04 still needs action'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 BEGIN
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  PERFORM pg_temp.ack(s.source_user,s.claim_id,false,'PARTIAL_HANDOVER',gen_random_uuid());
  before:=pg_temp.custody();
  r:=pg_temp.respond(s.ngo_id,s.claim_id,false,NULL,gen_random_uuid());
  IF r->>'outcome'<>'NGO_WITHDREW' OR pg_temp.status(s.claim_id)<>'DISPUTED/NGO_WITHDREW' OR pg_temp.custody()<>before THEN RAISE EXCEPTION 'B04 withdrew %',r; END IF;
  IF (SELECT donation_status FROM public.donations WHERE donation_id=s.donation_id)<>'COLLECTED' THEN RAISE EXCEPTION 'B04 stock reversed'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('B04 NGO responds once: maintains (replay identical, second answer refused) or withdraws; donor notified; no stock reversal; custody unchanged');
END $$;

-- B05 hub admin confirms each batch separately (same admin for two hubs)
DO $$ DECLARE a record; b record; r jsonb; before text; l jsonb; BEGIN
 SELECT * INTO STRICT a FROM hubs WHERE n=1; SELECT * INTO STRICT b FROM hubs WHERE n=2;
 BEGIN
  SET LOCAL session_replication_role=replica;  -- fixture admins lack hub_admin_profiles rows
  UPDATE public.community_hubs SET admin_user_id=a.source_user WHERE hub_id=b.hub_id;  -- one admin, two hubs (test only)
  SET LOCAL session_replication_role=origin;
  PERFORM pg_temp.complete(a.ngo_id,a.claim_id); PERFORM pg_temp.complete(b.ngo_id,b.claim_id);
  before:=pg_temp.custody();
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(pg_temp.hubact(a.source_user,a.hub_id)) x WHERE x->>'event_type'='HANDOVER_CONFIRMATION_REQUESTED'
       AND x->>'batch_id'=a.batch_id::text AND (x->>'needs_action')::boolean)
  THEN RAISE EXCEPTION 'B05 hub not asked %',pg_temp.hubact(a.source_user,a.hub_id); END IF;
  r:=pg_temp.ack(a.source_user,a.claim_id,true,NULL,gen_random_uuid());
  IF r->>'outcome'<>'CONFIRMED' OR r->>'reference' NOT LIKE 'HB-%' THEN RAISE EXCEPTION 'B05 a %',r; END IF;
  IF pg_temp.status(b.claim_id)<>'AWAITING_CONFIRMATION' THEN RAISE EXCEPTION 'B05 b changed by a'; END IF;
  r:=pg_temp.ack(a.source_user,b.claim_id,false,'OTHER',gen_random_uuid());
  IF r->>'outcome'<>'DISPUTED' THEN RAISE EXCEPTION 'B05 b %',r; END IF;
  IF pg_temp.status(a.claim_id)<>'CONFIRMED' OR pg_temp.status(b.claim_id)<>'DISPUTED/AWAITING_NGO' OR pg_temp.custody()<>before THEN RAISE EXCEPTION 'B05 state'; END IF;
  IF (SELECT inventory_status FROM public.hub_inventory WHERE donation_id IN (SELECT donation_id FROM public.hub_batch_members WHERE batch_id=b.batch_id) LIMIT 1)<>'COLLECTED'
  OR (SELECT batch_status FROM public.hub_batches WHERE batch_id=b.batch_id)<>'COLLECTED' THEN RAISE EXCEPTION 'B05 inventory'; END IF;
  l:=pg_temp.list(a.source_user,'HUB_ADMIN',a.hub_id,NULL);
  IF jsonb_array_length(l->'rows')<>1 OR l->'rows'->0->>'batch_id'<>a.batch_id::text THEN RAISE EXCEPTION 'B05 list scoped to hub %',l; END IF;
  IF (SELECT actor_role FROM public.handover_acknowledgements WHERE claim_id=a.claim_id)<>'HUB_ADMIN'
  OR (SELECT hub_id FROM public.handover_acknowledgements WHERE claim_id=a.claim_id)<>a.hub_id THEN RAISE EXCEPTION 'B05 row'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('B05 hub admin answers each batch separately (YES one, NO the other); hub activity asks per batch; inventory and batches stay COLLECTED; list scoped per hub');
END $$;

-- B06 permissions
DO $$ DECLARE s record; h record; h2 record; r jsonb; other uuid; md uuid; cnt int:=0; BEGIN
 SELECT * INTO STRICT s FROM direct; SELECT * INTO STRICT h FROM hubs WHERE n=1; SELECT * INTO STRICT h2 FROM hubs WHERE n=2;
 SELECT donor_user_id INTO md FROM member_donor;
 SELECT user_id INTO other FROM public.user_profiles WHERE role='DONOR' AND user_id<>s.source_user LIMIT 1;
 BEGIN
  -- claim still ACTIVE: no request yet
  r:=pg_temp.ack(s.source_user,s.claim_id,true,NULL,gen_random_uuid()); IF r->>'error'<>'HANDOVER_ACK_FORBIDDEN' THEN RAISE EXCEPTION 'B06 active %',r; END IF; cnt:=cnt+1;
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id); PERFORM pg_temp.complete(h.ngo_id,h.claim_id);
  FOR r IN SELECT * FROM (VALUES
    (pg_temp.ack(s.ngo_id,s.claim_id,true,NULL,gen_random_uuid())),            -- NGO cannot confirm itself
    (pg_temp.ack(other,s.claim_id,true,NULL,gen_random_uuid())),               -- another donor
    (pg_temp.ack(h.source_user,s.claim_id,true,NULL,gen_random_uuid())),       -- a hub admin on a household pickup
    (pg_temp.ack(md,h.claim_id,true,NULL,gen_random_uuid())),                  -- donor of a batch member
    (pg_temp.ack(h2.source_user,h.claim_id,true,NULL,gen_random_uuid())),      -- admin of another hub
    (pg_temp.ack(h.ngo_id,h.claim_id,false,'OTHER',gen_random_uuid())),        -- NGO on its batch
    (pg_temp.ack(NULL,s.claim_id,true,NULL,gen_random_uuid()))) v(x) LOOP
    IF r->>'error' NOT IN ('HANDOVER_ACK_FORBIDDEN','UNAUTHENTICATED') THEN RAISE EXCEPTION 'B06 ack refusal %',r; END IF; cnt:=cnt+1;
  END LOOP;
  r:=pg_temp.as_user(NULL,format('SELECT public.acknowledge_my_handover(%L,true,NULL,%L)',s.claim_id,gen_random_uuid()),'anon');
  IF r->>'error' NOT LIKE 'permission denied%' THEN RAISE EXCEPTION 'B06 anon %',r; END IF; cnt:=cnt+1;
  PERFORM pg_temp.ack(s.source_user,s.claim_id,false,'OTHER',gen_random_uuid());
  FOR r IN SELECT * FROM (VALUES
    (pg_temp.respond(s.source_user,s.claim_id,true,NULL,gen_random_uuid())),   -- donor cannot answer for NGO
    (pg_temp.respond(h.ngo_id,s.claim_id,true,NULL,gen_random_uuid())),       -- another NGO (when different)
    (pg_temp.respond(h.source_user,s.claim_id,true,NULL,gen_random_uuid()))) v(x) LOOP
    IF r->>'error' NOT IN ('HANDOVER_DISPUTE_FORBIDDEN') AND NOT (h.ngo_id=s.ngo_id AND r ? 'outcome') THEN RAISE EXCEPTION 'B06 respond refusal %',r; END IF; cnt:=cnt+1;
  END LOOP;
  r:=pg_temp.respond(s.ngo_id,h.claim_id,true,NULL,gen_random_uuid());
  IF r->>'error' NOT IN ('HANDOVER_DISPUTE_NOT_FOUND','HANDOVER_DISPUTE_FORBIDDEN') THEN RAISE EXCEPTION 'B06 no dispute %',r; END IF; cnt:=cnt+1;
  -- read scope
  r:=pg_temp.list(s.source_user,'HUB_ADMIN',h.hub_id,NULL); IF r->>'error'<>'HANDOVER_ACK_SCOPE_FORBIDDEN' THEN RAISE EXCEPTION 'B06 read scope %',r; END IF; cnt:=cnt+1;
  r:=pg_temp.list(other,'DONOR',NULL,s.claim_id); IF jsonb_array_length(r->'rows')<>0 THEN RAISE EXCEPTION 'B06 other donor sees %',r; END IF; cnt:=cnt+1;
  r:=pg_temp.list(md,'DONOR',NULL,h.claim_id); IF jsonb_array_length(r->'rows')<>0 THEN RAISE EXCEPTION 'B06 member donor sees %',r; END IF; cnt:=cnt+1;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES (format('B06 %s permission refusals: active claim, NGO, other donor, hub admin on household, batch-member donor, other hub admin, signed out, anon; dispute response only by the claim NGO; read scoped', cnt));
END $$;

-- B07 24-hour counterpart window and separate 24-hour NGO response window
DO $$ DECLARE s record; r jsonb; f jsonb; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN  -- 23h59m after completion: still accepted
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  UPDATE handover_private.config SET activated_at=now()-interval '30 days';
  UPDATE public.donation_claims SET closed_at=clock_timestamp()-interval '23 hours 59 minutes' WHERE claim_id=s.claim_id;
  IF pg_temp.status(s.claim_id)<>'AWAITING_CONFIRMATION' THEN RAISE EXCEPTION 'B07 23h59 %',pg_temp.status(s.claim_id); END IF;
  r:=pg_temp.ack(s.source_user,s.claim_id,true,NULL,gen_random_uuid());
  IF r->>'outcome'<>'CONFIRMED' THEN RAISE EXCEPTION 'B07 23h59 ack %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 BEGIN  -- 24h + 1s: UNACKNOWLEDGED, never confirmed; answer refused; both sides told
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  UPDATE handover_private.config SET activated_at=now()-interval '30 days';
  UPDATE public.donation_claims SET closed_at=clock_timestamp()-interval '24 hours 1 second' WHERE claim_id=s.claim_id;
  IF pg_temp.status(s.claim_id)<>'UNACKNOWLEDGED' THEN RAISE EXCEPTION 'B07 status %',pg_temp.status(s.claim_id); END IF;
  r:=pg_temp.ack(s.source_user,s.claim_id,true,NULL,gen_random_uuid());
  IF r->>'error'<>'HANDOVER_ACK_WINDOW_CLOSED' THEN RAISE EXCEPTION 'B07 late %',r; END IF;
  IF EXISTS (SELECT 1 FROM public.handover_acknowledgements WHERE claim_id=s.claim_id) THEN RAISE EXCEPTION 'B07 row'; END IF;
  f:=pg_temp.feed(s.ngo_id,'NGO',NULL);
  IF NOT pg_temp.has_event(f,'HANDOVER_UNACKNOWLEDGED',false) OR pg_temp.has_event(f,'HANDOVER_CONFIRMED') THEN RAISE EXCEPTION 'B07 NGO feed %',f; END IF;
  f:=pg_temp.feed(s.source_user,'DONOR',NULL);
  IF NOT pg_temp.has_event(f,'HANDOVER_UNACKNOWLEDGED') OR pg_temp.has_event(f,'HANDOVER_CONFIRMATION_REQUESTED',true) THEN RAISE EXCEPTION 'B07 donor feed %',f; END IF;
  r:=pg_temp.list(s.ngo_id,'NGO',NULL,s.claim_id);
  IF r->'rows'->0->>'status'<>'UNACKNOWLEDGED' OR (r->'rows'->0->>'can_acknowledge')::boolean THEN RAISE EXCEPTION 'B07 list %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 BEGIN  -- dispute older than 24h: NGO_NO_RESPONSE, response refused
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  PERFORM pg_temp.ack(s.source_user,s.claim_id,false,'OTHER',gen_random_uuid());
  SET LOCAL session_replication_role=replica;   -- test-only clock shift of immutable evidence
  UPDATE public.handover_acknowledgements SET submitted_at=clock_timestamp()-interval '24 hours 1 second' WHERE claim_id=s.claim_id;
  SET LOCAL session_replication_role=origin;
  IF pg_temp.status(s.claim_id)<>'DISPUTED/NGO_NO_RESPONSE' THEN RAISE EXCEPTION 'B07 nr %',pg_temp.status(s.claim_id); END IF;
  r:=pg_temp.respond(s.ngo_id,s.claim_id,true,NULL,gen_random_uuid());
  IF r->>'error'<>'HANDOVER_DISPUTE_WINDOW_CLOSED' THEN RAISE EXCEPTION 'B07 late response %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('B07 windows: answer accepted at 23h59m; at 24h+1s UNACKNOWLEDGED (not confirmed), answer refused, NGO and donor notified; NGO response after 24h refused, NGO_NO_RESPONSE');
END $$;

-- B08 history: pickups completed before activation are NOT_REQUESTED and unchanged
DO $$ DECLARE o record; r jsonb; BEGIN
 SELECT * INTO STRICT o FROM old_done;
 IF pg_temp.status(o.claim_id)<>'NOT_REQUESTED' THEN RAISE EXCEPTION 'B08 %',pg_temp.status(o.claim_id); END IF;
 r:=pg_temp.ack(o.donor_user_id,o.claim_id,true,NULL,gen_random_uuid());
 IF r->>'error'<>'HANDOVER_ACK_NOT_REQUESTED' THEN RAISE EXCEPTION 'B08 ack %',r; END IF;
 r:=pg_temp.list(o.donor_user_id,'DONOR',NULL,NULL);
 IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'rows') x WHERE x->>'claim_id'=o.claim_id::text) THEN RAISE EXCEPTION 'B08 listed'; END IF;
 r:=pg_temp.list(o.donor_user_id,'DONOR',NULL,o.claim_id);
 IF r->'rows'->0->>'status'<>'NOT_REQUESTED' THEN RAISE EXCEPTION 'B08 subject %',r; END IF;
 IF pg_temp.has_event(pg_temp.feed(o.donor_user_id,'DONOR',NULL),'HANDOVER_CONFIRMATION_REQUESTED') THEN RAISE EXCEPTION 'B08 feed'; END IF;
 INSERT INTO pass VALUES ('B08 history preserved: pickup completed before activation is NOT_REQUESTED, cannot be answered, not listed or notified');
END $$;

-- B09 reconciliation-collected claims are already two-party (RECONCILED_CONFIRMED)
DO $$ DECLARE s record; r jsonb; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  UPDATE public.donation_claims SET close_reason='RECONCILED_HANDOVER_CONFIRMED' WHERE claim_id=s.claim_id;  -- as coord_decide sets it
  IF pg_temp.status(s.claim_id)<>'RECONCILED_CONFIRMED' THEN RAISE EXCEPTION 'B09 %',pg_temp.status(s.claim_id); END IF;
  r:=pg_temp.ack(s.source_user,s.claim_id,true,NULL,gen_random_uuid());
  IF r->>'error'<>'HANDOVER_ACK_NOT_REQUESTED' THEN RAISE EXCEPTION 'B09 ack %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('B09 a claim collected by mutual reconciliation is RECONCILED_CONFIRMED and is not asked again');
END $$;

-- B10 input validation
DO $$ DECLARE s record; r jsonb; cnt int:=0; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  FOR r IN SELECT * FROM (VALUES
    (pg_temp.ack(s.source_user,s.claim_id,false,NULL,gen_random_uuid())),
    (pg_temp.ack(s.source_user,s.claim_id,false,'BAD',gen_random_uuid())),
    (pg_temp.ack(s.source_user,s.claim_id,true,'OTHER',gen_random_uuid()))) v(x) LOOP
    IF r->>'error'<>'HANDOVER_ACK_REASON_INVALID' THEN RAISE EXCEPTION 'B10 reason %',r; END IF; cnt:=cnt+1;
  END LOOP;
  r:=pg_temp.ack(s.source_user,s.claim_id,NULL,NULL,gen_random_uuid()); IF r->>'error'<>'CLAIM_ANSWER_AND_REQUEST_REQUIRED' THEN RAISE EXCEPTION 'B10 null %',r; END IF; cnt:=cnt+1;
  r:=pg_temp.ack(s.source_user,s.claim_id,true,NULL,NULL); IF r->>'error'<>'CLAIM_ANSWER_AND_REQUEST_REQUIRED' THEN RAISE EXCEPTION 'B10 null req %',r; END IF; cnt:=cnt+1;
  PERFORM pg_temp.ack(s.source_user,s.claim_id,false,'OTHER',gen_random_uuid());
  r:=pg_temp.respond(s.ngo_id,s.claim_id,true,repeat('x',281),gen_random_uuid()); IF r->>'error'<>'HANDOVER_NOTE_TOO_LONG' THEN RAISE EXCEPTION 'B10 note %',r; END IF; cnt:=cnt+1;
  IF EXISTS (SELECT 1 FROM public.handover_acknowledgements WHERE claim_id=s.claim_id AND ngo_request_id IS NOT NULL) THEN RAISE EXCEPTION 'B10 partial write'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES (format('B10 %s invalid inputs refused (missing/invalid reason, reason on YES, null answer/request, note > 280)', cnt));
END $$;

-- B11 idempotency
DO $$ DECLARE s record; a jsonb; b jsonb; req uuid:='00000000-0000-4000-8000-0000000000bb'; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  a:=pg_temp.ack(s.source_user,s.claim_id,true,NULL,req);
  b:=pg_temp.ack(s.source_user,s.claim_id,true,NULL,req);
  IF a IS DISTINCT FROM b OR a->>'outcome'<>'CONFIRMED' THEN RAISE EXCEPTION 'B11 replay % %',a,b; END IF;
  b:=pg_temp.ack(s.source_user,s.claim_id,false,'OTHER',req);
  IF b->>'error'<>'REQUEST_PAYLOAD_CONFLICT' THEN RAISE EXCEPTION 'B11 conflict %',b; END IF;
  b:=pg_temp.ack(s.source_user,s.claim_id,false,'OTHER',gen_random_uuid());
  IF b->>'error'<>'HANDOVER_ACK_ALREADY_RECORDED' THEN RAISE EXCEPTION 'B11 second %',b; END IF;
  IF (SELECT count(*) FROM public.handover_acknowledgements WHERE claim_id=s.claim_id)<>1
  OR (SELECT count(*) FROM public.audit_events WHERE claim_id=s.claim_id AND event_type LIKE 'HANDOVER_%')<>1 THEN RAISE EXCEPTION 'B11 duplicates'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('B11 idempotent: same request replays the same receipt; changed payload REQUEST_PAYLOAD_CONFLICT; a second statement is refused; one row and one audit event');
END $$;

-- B12 immutable evidence
DO $$ DECLARE s record; cnt int:=0; BEGIN
 SELECT * INTO STRICT s FROM direct;
 BEGIN
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id);
  PERFORM pg_temp.ack(s.source_user,s.claim_id,false,'OTHER',gen_random_uuid());
  BEGIN UPDATE public.handover_acknowledgements SET handed_over=true, reason=NULL WHERE claim_id=s.claim_id; RAISE EXCEPTION 'B12 update allowed';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'HANDOVER_ACK_IMMUTABLE' THEN RAISE; END IF; cnt:=cnt+1; END;
  BEGIN UPDATE public.handover_acknowledgements SET submitted_at=now() WHERE claim_id=s.claim_id; RAISE EXCEPTION 'B12 time allowed';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'HANDOVER_ACK_IMMUTABLE' THEN RAISE; END IF; cnt:=cnt+1; END;
  BEGIN DELETE FROM public.handover_acknowledgements WHERE claim_id=s.claim_id; RAISE EXCEPTION 'B12 delete allowed';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'HANDOVER_ACK_IMMUTABLE' THEN RAISE; END IF; cnt:=cnt+1; END;
  BEGIN TRUNCATE public.handover_acknowledgements; RAISE EXCEPTION 'B12 truncate allowed';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'HANDOVER_ACK_IMMUTABLE' THEN RAISE; END IF; cnt:=cnt+1; END;
  PERFORM pg_temp.respond(s.ngo_id,s.claim_id,false,NULL,gen_random_uuid());
  BEGIN UPDATE public.handover_acknowledgements SET ngo_collected=true WHERE claim_id=s.claim_id; RAISE EXCEPTION 'B12 response changed';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'HANDOVER_ACK_IMMUTABLE' THEN RAISE; END IF; cnt:=cnt+1; END;
  BEGIN UPDATE public.audit_events SET outcome='X' WHERE claim_id=s.claim_id AND event_type='HANDOVER_DISPUTED'; RAISE EXCEPTION 'B12 audit changed';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM LIKE 'B12%' THEN RAISE; END IF; cnt:=cnt+1; END;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES (format('B12 %s tamper attempts refused even as table owner: change answer, change time, delete, truncate, change NGO response, change audit', cnt));
END $$;

-- B13 the whole lifecycle never changes custody or routing; read RPC shows no location data
DO $$ DECLARE s record; h record; r jsonb; before text; BEGIN
 SELECT * INTO STRICT s FROM direct; SELECT * INTO STRICT h FROM hubs WHERE n=1;
 BEGIN
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id); PERFORM pg_temp.complete(h.ngo_id,h.claim_id);
  before:=pg_temp.custody();
  PERFORM pg_temp.list(s.source_user,'DONOR',NULL,NULL); PERFORM pg_temp.feed(s.ngo_id,'NGO',NULL);
  PERFORM pg_temp.ack(s.source_user,s.claim_id,false,'NGO_DID_NOT_ARRIVE',gen_random_uuid());
  PERFORM pg_temp.respond(s.ngo_id,s.claim_id,true,'Delivered at 3 pm',gen_random_uuid());
  PERFORM pg_temp.ack(h.source_user,h.claim_id,false,'ITEMS_STILL_HERE',gen_random_uuid());
  PERFORM pg_temp.respond(h.ngo_id,h.claim_id,false,NULL,gen_random_uuid());
  IF pg_temp.custody()<>before THEN RAISE EXCEPTION 'B13 custody or routing changed'; END IF;
  r:=pg_temp.list(s.ngo_id,'NGO',NULL,s.claim_id);
  IF r::text ~* '(latitude|longitude|address|phone|contact)' THEN RAISE EXCEPTION 'B13 location leaked %',r; END IF;
  IF (r->'rows'->0->>'can_respond')::boolean OR r->'rows'->0->>'dispute_state'<>'NGO_MAINTAINS' THEN RAISE EXCEPTION 'B13 flags %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('B13 full dispute lifecycle (household + hub, maintain + withdraw) leaves donations, listings, inventory, batches, claims, leases, tasks, route items, bindings, routes, stops and reconciliation identical; read RPC has no location/contact fields');
END $$;

-- B14 honest wording: an NGO report is never called "confirmed"
DO $$ DECLARE s record; h record; f jsonb; BEGIN
 SELECT * INTO STRICT s FROM direct; SELECT * INTO STRICT h FROM hubs WHERE n=1;
 BEGIN
  PERFORM pg_temp.complete(s.ngo_id,s.claim_id); PERFORM pg_temp.complete(h.ngo_id,h.claim_id);
  f:=pg_temp.feed(s.source_user,'DONOR',NULL);
  IF f::text LIKE '%Collection was confirmed%' OR NOT f::text LIKE '%The NGO reported collecting your donation.%' THEN RAISE EXCEPTION 'B14 donor %',f; END IF;
  f:=pg_temp.hubact(h.source_user,h.hub_id);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(f) x WHERE x->>'title'='NGO reported batch collected' AND x->>'batch_id'=h.batch_id::text)
  OR EXISTS (SELECT 1 FROM jsonb_array_elements(f) x WHERE x->>'title'='Batch collected') THEN RAISE EXCEPTION 'B14 hub %',f; END IF;
  f:=pg_temp.feed(h.source_user,'HUB_ADMIN',h.hub_id);
  IF NOT pg_temp.has_event(f,'HANDOVER_CONFIRMATION_REQUESTED',true)
  OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(f) e WHERE e->>'event_type'='HANDOVER_CONFIRMATION_REQUESTED' AND e->>'target_type'='hubBatch' AND e->>'message' LIKE '%HB-%') THEN RAISE EXCEPTION 'B14 hub feed %',f; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('B14 wording: donors see "The NGO reported collecting your donation.", hub sees "NGO reported batch collected"; hub feed request opens the batch and shows its HB reference');
END $$;

-- B15 grants
DO $$ BEGIN
 IF has_function_privilege('anon','public.acknowledge_my_handover(uuid,boolean,text,uuid)','EXECUTE')
 OR has_function_privilege('anon','public.respond_to_my_handover_dispute(uuid,boolean,text,uuid)','EXECUTE')
 OR has_function_privilege('anon','public.get_my_handover_acknowledgements(text,uuid,uuid)','EXECUTE')
 OR NOT has_function_privilege('authenticated','public.acknowledge_my_handover(uuid,boolean,text,uuid)','EXECUTE')
 OR has_table_privilege('authenticated','public.handover_acknowledgements','SELECT')
 OR has_table_privilege('authenticated','public.handover_acknowledgements','INSERT')
 OR has_schema_privilege('authenticated','handover_private','USAGE')
 OR has_schema_privilege('anon','handover_private','USAGE') THEN RAISE EXCEPTION 'B15 grants'; END IF;
 INSERT INTO pass VALUES ('B15 RPCs executable by authenticated only; table and private schema not reachable by clients');
END $$;

-- B16 fixture unchanged by the whole suite
DO $$ BEGIN
 IF pg_temp.custody()<>(SELECT h FROM fixture)
 OR (SELECT md5(coalesce(string_agg(to_jsonb(a)::text,','),'')) FROM public.handover_acknowledgements a)<>(SELECT acks FROM fixture) THEN
  RAISE EXCEPTION 'B16 fixture changed'; END IF;
 INSERT INTO pass VALUES ('B16 fixture unchanged after the suite (tests isolated)');
END $$;

SELECT 'PASS ' || name FROM pass;
