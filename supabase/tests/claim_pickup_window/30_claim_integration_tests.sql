-- claim_listing end-to-end (real clock), single session. Run on a freshly rebuilt DB.
-- Hub listings use hours that do not depend on the time of day of the test run.
\set ON_ERROR_STOP 1
CREATE TEMP TABLE pass(n serial, name text);
GRANT ALL ON pass TO authenticated;
GRANT ALL ON SEQUENCE pass_n_seq TO authenticated;

CREATE FUNCTION pg_temp.claim_as(p_ngo uuid, p_listing uuid, p_request uuid) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; BEGIN
 PERFORM set_config('request.jwt.claim.sub',p_ngo::text,true);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 SET LOCAL ROLE authenticated;
 r:=public.claim_listing(p_listing,p_request);
 RESET ROLE;
 RETURN r;
END $$;

CREATE FUNCTION pg_temp.rows_for(p_listing uuid) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object(
  'claims',(SELECT count(*) FROM public.donation_claims WHERE listing_id=p_listing),
  'leases',(SELECT count(*) FROM public.claim_leases le JOIN public.donation_claims c USING(claim_id) WHERE c.listing_id=p_listing),
  'tasks',(SELECT count(*) FROM public.pickup_tasks WHERE listing_id=p_listing),
  'listing_status',(SELECT listing_status FROM public.listings WHERE listing_id=p_listing),
  'listing_version',(SELECT listing_version FROM public.listings WHERE listing_id=p_listing),
  'donation_status',(SELECT string_agg(d.donation_status,',' ORDER BY d.donation_id) FROM public.donations d
     JOIN public.listings l ON l.listing_id=p_listing
     WHERE d.donation_id=l.donation_id OR d.donation_id IN (SELECT donation_id FROM public.hub_batch_members m WHERE m.batch_id=l.batch_id)),
  'failures',(SELECT count(*) FROM public.operation_failure_events WHERE listing_id=p_listing)) $$;

CREATE FUNCTION pg_temp.closed_during_lease() RETURNS jsonb LANGUAGE sql AS $$
 -- Open only on the weekday three days from now (KL): never within a 6-hour lease.
 SELECT jsonb_build_object(to_char((now() AT TIME ZONE 'Asia/Kuala_Lumpur')+interval '3 days','dy'),
   jsonb_build_array(jsonb_build_object('open','10:00','close','17:00'))) $$;

CREATE FUNCTION pg_temp.always_open() RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_object_agg(d, jsonb_build_array(jsonb_build_object('open','00:00','close','24:00')))
 FROM unnest(array['mon','tue','wed','thu','fri','sat','sun']) d $$;

-- I01-I03 hub closed throughout the lease: refused, nothing written, replayable ---------------
DO $t$ DECLARE l uuid:=test_cw.make_batch(); req uuid:=gen_random_uuid(); r jsonb; before jsonb; after jsonb;
 ngo uuid:='a0000000-0000-4000-8000-00000000000a'; BEGIN
 PERFORM test_cw.set_hours(pg_temp.closed_during_lease());
 before:=pg_temp.rows_for(l);
 r:=pg_temp.claim_as(ngo,l,req);
 ASSERT r->>'outcome'='INELIGIBLE' AND r->>'reason_code'='PICKUP_WINDOW_UNAVAILABLE' AND r->>'claim_id' IS NULL
   AND (r->>'replayed')::boolean=false, r::text;
 after:=pg_temp.rows_for(l);
 ASSERT after=before, format('changed: %s -> %s',before,after);
 ASSERT after->>'claims'='0' AND after->>'leases'='0' AND after->>'tasks'='0' AND after->>'listing_status'='AVAILABLE'
   AND after->>'donation_status'='BATCHED' AND after->>'failures'='0';
 INSERT INTO pass(name) VALUES ('I01 hub closed throughout the lease: INELIGIBLE / PICKUP_WINDOW_UNAVAILABLE; no claim, lease, task, donation or listing change, no failure event');
 ASSERT (SELECT outcome='INELIGIBLE' AND reason_code='PICKUP_WINDOW_UNAVAILABLE' AND result_claim_id IS NULL
   FROM public.claim_requests WHERE request_id=req);
 ASSERT (SELECT count(*) FROM public.audit_events WHERE request_id=req AND event_type='CLAIM_ATTEMPT'
   AND outcome='REJECTED' AND reason_code='PICKUP_WINDOW_UNAVAILABLE' AND resulting_state='AVAILABLE' AND claim_id IS NULL)=1;
 INSERT INTO pass(name) VALUES ('I02 the refusal is a terminal claim request and one REJECTED CLAIM_ATTEMPT audit event (like other rejections)');
 PERFORM test_cw.set_hours(pg_temp.always_open());
 r:=pg_temp.claim_as(ngo,l,req);
 ASSERT r->>'outcome'='INELIGIBLE' AND r->>'reason_code'='PICKUP_WINDOW_UNAVAILABLE' AND (r->>'replayed')::boolean, r::text;
 ASSERT pg_temp.rows_for(l)=before;
 ASSERT (SELECT count(*) FROM public.audit_events WHERE request_id=req AND event_type='CLAIM_ATTEMPT')=1;
 INSERT INTO pass(name) VALUES ('I03 replaying the same request ID returns the stored refusal (replayed=true) even after the hub opens; no new rows or audit');
 r:=pg_temp.claim_as(ngo,l,gen_random_uuid());
 ASSERT r->>'outcome'='SUCCESS' AND r->>'claim_id' IS NOT NULL, r::text;
 after:=pg_temp.rows_for(l);
 ASSERT after->>'claims'='1' AND after->>'leases'='1' AND after->>'tasks'='1' AND after->>'listing_status'='CLAIMED'
   AND after->>'donation_status'='CLAIMED';
 INSERT INTO pass(name) VALUES ('I04 after the hub hours change, a new request uses the latest hours and the normal claim succeeds');
END $t$;

-- I05 successful claim: lease is still 360 min, task confirmed --------------------------------
DO $t$ DECLARE l uuid:=test_cw.make_batch(); r jsonb; le public.claim_leases%rowtype; BEGIN
 PERFORM test_cw.set_hours(pg_temp.always_open());
 r:=pg_temp.claim_as('b0000000-0000-4000-8000-00000000000b',l,gen_random_uuid());
 ASSERT r->>'outcome'='SUCCESS', r::text;
 SELECT * INTO le FROM public.claim_leases WHERE claim_id=(r->>'claim_id')::uuid;
 ASSERT le.lease_status='ACTIVE' AND le.expires_at-le.issued_at BETWEEN interval '359 minutes 59 seconds' AND interval '360 minutes 1 second',
   format('%s %s',le.issued_at,le.expires_at);
 ASSERT (SELECT task_status FROM public.pickup_tasks WHERE claim_id=(r->>'claim_id')::uuid)='CONFIRMED';
 ASSERT (SELECT count(*) FROM public.audit_events WHERE claim_id=(r->>'claim_id')::uuid AND event_type='CLAIM_ATTEMPT' AND outcome='SUCCESS')=1;
 INSERT INTO pass(name) VALUES ('I05 accepted claim unchanged: ACTIVE 360 min lease, CONFIRMED task, SUCCESS audit');
END $t$;

-- I06-I08 missing/invalid hub hours fail closed; household availability limits ---------------
DO $t$ DECLARE l uuid; r jsonb; ngo uuid:='a0000000-0000-4000-8000-00000000000a'; BEGIN
 l:=test_cw.make_batch();
 PERFORM test_cw.set_hours('{}');
 r:=pg_temp.claim_as(ngo,l,gen_random_uuid());
 ASSERT r->>'reason_code'='PICKUP_WINDOW_UNAVAILABLE', r::text;
 PERFORM test_cw.set_hours('{"mon":[{"open":"bad","close":"24:00"}]}');
 r:=pg_temp.claim_as(ngo,l,gen_random_uuid());
 ASSERT r->>'reason_code'='PICKUP_WINDOW_UNAVAILABLE', r::text;
 ASSERT pg_temp.rows_for(l)->>'claims'='0';
 INSERT INTO pass(name) VALUES ('I06 missing ({}) and invalid hub hours: claim refused (fail closed)');
 l:=test_cw.make_direct(NULL, now()+interval '5 minutes');
 r:=pg_temp.claim_as(ngo,l,gen_random_uuid());
 ASSERT r->>'outcome'='INELIGIBLE' AND r->>'reason_code'='PICKUP_WINDOW_UNAVAILABLE', r::text;
 ASSERT pg_temp.rows_for(l)->>'donation_status'='AVAILABLE';
 INSERT INTO pass(name) VALUES ('I07 household donation available for only 5 more minutes: refused, donation stays AVAILABLE');
 -- A household listing at the time of this run: the claim must agree with the check.
 l:=test_cw.make_direct();
 r:=pg_temp.claim_as(ngo,l,gen_random_uuid());
 ASSERT (r->>'outcome'='SUCCESS')=(SELECT (local_h>time '03:25' AND local_h<=time '17:50')
   FROM (SELECT (now() AT TIME ZONE 'Asia/Kuala_Lumpur')::time local_h) x), r::text;
 INSERT INTO pass(name) VALUES ('I08 household listing at the current KL time: outcome '||(r->>'outcome')||coalesce(' / '||(r->>'reason_code'),'')||' as expected for '||to_char(now() AT TIME ZONE 'Asia/Kuala_Lumpur','HH24:MI'));
END $t$;

-- I09 existing rejection reasons keep priority (window check runs last) -----------------------
DO $t$ DECLARE l uuid:=test_cw.make_batch(); r jsonb; BEGIN
 PERFORM test_cw.set_hours('{}');
 SET LOCAL session_replication_role = replica;
 UPDATE public.listings SET listing_status='CLAIMED' WHERE listing_id=l;
 SET LOCAL session_replication_role = origin;
 r:=pg_temp.claim_as('a0000000-0000-4000-8000-00000000000a',l,gen_random_uuid());
 ASSERT r->>'outcome'='CONFLICT' AND r->>'reason_code'='CLAIM_CONFLICT', r::text;
 INSERT INTO pass(name) VALUES ('I09 an already-claimed listing still reports CONFLICT / CLAIM_CONFLICT, not the window reason');
END $t$;

-- I10 lease recovery unchanged ------------------------------------------------------------------
DO $t$ DECLARE l uuid:=test_cw.make_batch(); r jsonb; n integer; c uuid; BEGIN
 PERFORM test_cw.set_hours(pg_temp.always_open());
 r:=pg_temp.claim_as('a0000000-0000-4000-8000-00000000000a',l,gen_random_uuid());
 c:=(r->>'claim_id')::uuid;
 SET LOCAL session_replication_role = replica;
 UPDATE public.claim_leases SET issued_at=clock_timestamp()-interval '7 hours', expires_at=clock_timestamp()-interval '1 hour' WHERE claim_id=c;
 SET LOCAL session_replication_role = origin;
 n:=public.recover_expired_claims(100);
 ASSERT n>=1, 'recovered '||n;
 ASSERT (SELECT lease_status FROM public.claim_leases WHERE claim_id=c)<>'ACTIVE';
 ASSERT (SELECT claim_status FROM public.donation_claims WHERE claim_id=c)<>'ACTIVE';
 ASSERT (SELECT listing_status FROM public.listings WHERE listing_id=l)='AVAILABLE';
 INSERT INTO pass(name) VALUES ('I10 an expired claim is still recovered by recover_expired_claims and the listing becomes AVAILABLE again');
END $t$;

SELECT 'PASS '||name FROM pass ORDER BY n;
