-- Compatibility with Task A (early mutual no-handover). Runs on a disposable DB with BOTH
-- migrations applied. Each case rolls back.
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
CREATE FUNCTION pg_temp.answer(p_user uuid, p_claim uuid, p_yes boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE rc public.claim_reconciliation_cases%rowtype; BEGIN
 SELECT * INTO STRICT rc FROM public.claim_reconciliation_cases WHERE claim_id=p_claim;
 RETURN pg_temp.as_user(p_user, format('SELECT public.submit_claim_reconciliation_v2(%L,%L,%s,%s,%L)',
   p_claim, p_yes, rc.evidence_round, rc.evidence_version, gen_random_uuid()));
END $$;
CREATE FUNCTION pg_temp.status(p_claim uuid) RETURNS text LANGUAGE sql AS $$
 SELECT coalesce((SELECT status FROM handover_private.subjects() WHERE claim_id = p_claim), 'NOT_A_COMPLETED_CLAIM') $$;
CREATE TEMP TABLE cur AS
 SELECT b.route_id, b.ngo_id, t.task_id, t.claim_id, l.source_type, l.batch_id,
        routing_private.coord_counterpart(t.claim_id) AS source_user
   FROM routing_private.bindings b JOIN routing_private.items i USING(route_id)
   JOIN public.pickup_tasks t USING(task_id) JOIN public.listings l USING(listing_id)
  WHERE b.closed_at IS NULL AND t.task_status='DISPATCHED';

-- X01 Task A report + mutual NO -> released: never asked for a handover confirmation
DO $$ DECLARE s record; r jsonb; BEGIN
 SELECT * INTO STRICT s FROM cur WHERE source_type='HUB_BATCH' ORDER BY route_id LIMIT 1;
 BEGIN
  r:=pg_temp.as_user(s.ngo_id, format('SELECT public.report_my_unsuccessful_pickup(%L,''SOURCE_UNAVAILABLE'',%L)', s.claim_id, gen_random_uuid()));
  IF r->>'outcome'<>'REPORTED' THEN RAISE EXCEPTION 'X01 report %',r; END IF;
  r:=pg_temp.answer(s.source_user,s.claim_id,false);
  IF r->>'claim_status'<>'RELEASED' THEN RAISE EXCEPTION 'X01 release %',r; END IF;
  IF pg_temp.status(s.claim_id)<>'NOT_A_COMPLETED_CLAIM' THEN RAISE EXCEPTION 'X01 status %',pg_temp.status(s.claim_id); END IF;
  r:=pg_temp.as_user(s.source_user, format('SELECT public.acknowledge_my_handover(%L,true,NULL,%L)', s.claim_id, gen_random_uuid()));
  IF r->>'error'<>'HANDOVER_ACK_FORBIDDEN' THEN RAISE EXCEPTION 'X01 ack %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('X01 Task A report + mutual NO releases the claim; it is never asked for a handover confirmation');
END $$;

-- X02 Task A report, conflict, joint review, both YES -> COMPLETED by reconciliation:
--     already two-party, RECONCILED_CONFIRMED, not asked again
DO $$ DECLARE s record; r jsonb; rc record; BEGIN
 SELECT * INTO STRICT s FROM cur WHERE source_type='HUB_BATCH' ORDER BY route_id LIMIT 1;
 BEGIN
  PERFORM pg_temp.as_user(s.ngo_id, format('SELECT public.report_my_unsuccessful_pickup(%L,''ITEMS_NOT_READY'',%L)', s.claim_id, gen_random_uuid()));
  PERFORM pg_temp.answer(s.source_user,s.claim_id,true);
  SELECT * INTO rc FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id;
  PERFORM pg_temp.as_user(s.source_user, format('SELECT public.review_my_claim_reconciliation(%L,''REQUEST'',%s,%L)',s.claim_id,rc.evidence_version,gen_random_uuid()));
  SELECT * INTO rc FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id;
  PERFORM pg_temp.as_user(s.ngo_id, format('SELECT public.review_my_claim_reconciliation(%L,''ACCEPT'',%s,%L)',s.claim_id,rc.evidence_version,gen_random_uuid()));
  PERFORM pg_temp.answer(s.source_user,s.claim_id,true);
  r:=pg_temp.answer(s.ngo_id,s.claim_id,true);
  IF r->>'claim_status'<>'COMPLETED' THEN RAISE EXCEPTION 'X02 collect %',r; END IF;
  IF pg_temp.status(s.claim_id)<>'RECONCILED_CONFIRMED' THEN RAISE EXCEPTION 'X02 status %',pg_temp.status(s.claim_id); END IF;
  r:=pg_temp.as_user(s.source_user, format('SELECT public.acknowledge_my_handover(%L,true,NULL,%L)', s.claim_id, gen_random_uuid()));
  IF r->>'error'<>'HANDOVER_ACK_NOT_REQUESTED' THEN RAISE EXCEPTION 'X02 ack %',r; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('X02 Task A conflict -> joint review -> both YES collects; status RECONCILED_CONFIRMED (already two-party), no second request');
END $$;

-- X03 normal completion on the same DB is asked as usual; an open Task A case elsewhere is unaffected
DO $$ DECLARE s record; o record; r jsonb; BEGIN
 SELECT * INTO STRICT s FROM cur WHERE source_type='DIRECT_DONATION' LIMIT 1;
 SELECT * INTO STRICT o FROM cur WHERE source_type='HUB_BATCH' ORDER BY route_id LIMIT 1;
 BEGIN
  PERFORM pg_temp.as_user(o.ngo_id, format('SELECT public.report_my_unsuccessful_pickup(%L,''OTHER'',%L)', o.claim_id, gen_random_uuid()));
  r:=pg_temp.as_user(s.ngo_id, format('SELECT jsonb_build_object(''ok'',public.complete_pickup(%L,true)::text)', s.claim_id));
  IF r ? 'error' OR pg_temp.status(s.claim_id)<>'AWAITING_CONFIRMATION' THEN RAISE EXCEPTION 'X03 %',r; END IF;
  r:=pg_temp.as_user(s.source_user, format('SELECT public.acknowledge_my_handover(%L,false,''OTHER'',%L)', s.claim_id, gen_random_uuid()));
  IF r->>'outcome'<>'DISPUTED' THEN RAISE EXCEPTION 'X03 ack %',r; END IF;
  IF (SELECT case_status FROM public.claim_reconciliation_cases WHERE claim_id=o.claim_id)<>'OPEN'
  OR EXISTS (SELECT 1 FROM public.claim_reconciliation_cases WHERE claim_id=s.claim_id) THEN RAISE EXCEPTION 'X03 cases mixed'; END IF;
  RAISE SQLSTATE 'P0099';
 EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
 INSERT INTO pass VALUES ('X03 with both features active: a normal completion is asked and disputed independently; the dispute opens no reconciliation case; an open Task A case is unaffected');
END $$;

SELECT 'PASS ' || name FROM pass;
