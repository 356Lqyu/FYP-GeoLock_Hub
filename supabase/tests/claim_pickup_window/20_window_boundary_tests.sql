-- Deterministic claim-window tests: routing_private.claim_pickup_window(listing, fixed time).
-- Policy v3: household 09:00-18:00 KL, 10 min service; hub = operating_hours, 15 min service;
-- dispatch margin 15 min, strictly before lease expiry; lease 360 min.
-- 2026-12-01 is a Tuesday. Every block raises on failure.
\set ON_ERROR_STOP 1
CREATE TEMP TABLE pass(n serial, name text);

-- B01-B07 household --------------------------------------------------------------------
DO $t$ DECLARE l uuid:=test_cw.make_direct(); BEGIN
 ASSERT NOT test_cw.feasible(l,'2026-12-01 00:00:00'), 'midnight';
 ASSERT NOT test_cw.feasible(l,'2026-12-01 03:00:00'), '03:00 lease ends 09:00';
 INSERT INTO pass(name) VALUES ('B01 household claimed at midnight (lease ends 06:00) refused; 03:00 refused');
 -- Opening 09:00: needs lease end > 09:00 + 10 + 15 = 09:25, i.e. claim after 03:25.
 ASSERT NOT test_cw.feasible(l,'2026-12-01 03:24:59'), '03:24:59';
 ASSERT NOT test_cw.feasible(l,'2026-12-01 03:25:00'), '03:25:00 exactly (strict, as v3)';
 ASSERT test_cw.feasible(l,'2026-12-01 03:25:00.000001'), '03:25:00.000001';
 ASSERT test_cw.feasible(l,'2026-12-01 03:25:01'), '03:25:01';
 INSERT INTO pass(name) VALUES ('B02 opening boundary: 03:24:59 and exactly 03:25:00 refused (margin strictly before expiry), 03:25:00.000001 accepted');
 ASSERT test_cw.feasible(l,'2026-12-01 05:00:00');
 ASSERT test_cw.window_start(l,'2026-12-01 05:00:00')=test_cw.kl('2026-12-01 09:00:00');
 INSERT INTO pass(name) VALUES ('B03 household claimed before opening with enough lease accepted; pickup window starts 09:00 KL');
 ASSERT test_cw.feasible(l,'2026-12-01 12:00:00');
 ASSERT test_cw.window_start(l,'2026-12-01 12:00:00')=test_cw.kl('2026-12-01 12:00:00');
 INSERT INTO pass(name) VALUES ('B04 household claimed during hours accepted; window starts at claim time');
 -- Closing 18:00: 10 min service must end by 18:00.
 ASSERT test_cw.feasible(l,'2026-12-01 17:50:00'), '17:50:00 exactly fits';
 ASSERT NOT test_cw.feasible(l,'2026-12-01 17:50:01'), '17:50:01';
 ASSERT NOT test_cw.feasible(l,'2026-12-01 17:59:59'), '17:59:59';
 INSERT INTO pass(name) VALUES ('B05 closing boundary: 17:50:00 accepted (service ends 18:00), 17:50:01 refused');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 20:00:00'), '20:00';
 ASSERT NOT test_cw.feasible(l,'2026-12-01 23:59:59'), '23:59:59';
 ASSERT test_cw.feasible(l,'2026-12-02 03:30:00'), 'next-day 03:30';
 -- 03:30 KL is 19:30Z on the previous UTC date; the window is the KL morning.
 ASSERT test_cw.window_start(l,'2026-12-02 03:30:00')='2026-12-02 01:00:00+00';
 INSERT INTO pass(name) VALUES ('B06 evening/overnight claims refused; next-day 03:30 KL (previous UTC date) accepted with the KL 09:00 window');
 ASSERT (routing_private.claim_pickup_window(l,test_cw.kl('2026-12-01 05:00:00'))->>'lease_expires_at')::timestamptz
        =test_cw.kl('2026-12-01 11:00:00');
 ASSERT routing_private.claim_pickup_window(l,test_cw.kl('2026-12-01 00:00:00'))->>'reason'='PICKUP_WINDOW_UNAVAILABLE';
 INSERT INTO pass(name) VALUES ('B07 result carries lease expiry (claim time + 360 min) and reason PICKUP_WINDOW_UNAVAILABLE');
END $t$;

-- B08-B10 donation availability and listing expiry ---------------------------------------
DO $t$ DECLARE a uuid; b uuid; c uuid; BEGIN
 a:=test_cw.make_direct(NULL, test_cw.kl('2026-12-01 09:05:00'));
 ASSERT NOT test_cw.feasible(a,'2026-12-01 05:00:00');
 a:=test_cw.make_direct(NULL, test_cw.kl('2026-12-01 09:10:00'));
 ASSERT test_cw.feasible(a,'2026-12-01 05:00:00');
 INSERT INTO pass(name) VALUES ('B08 donation availability_end 09:05 leaves no 10 min pickup (refused); 09:10 fits (accepted)');
 b:=test_cw.make_direct(test_cw.kl('2026-12-01 11:00:00'), NULL);
 ASSERT NOT test_cw.feasible(b,'2026-12-01 05:00:00'), 'lease ends 11:00 at availability start';
 ASSERT NOT test_cw.feasible(b,'2026-12-01 05:25:00'), 'needs lease end > 11:25';
 ASSERT test_cw.feasible(b,'2026-12-01 05:25:01');
 ASSERT test_cw.window_start(b,'2026-12-01 06:00:00')=test_cw.kl('2026-12-01 11:00:00');
 INSERT INTO pass(name) VALUES ('B09 donation availability_start 11:00 moves the window; margin applies from 11:00');
 c:=test_cw.make_direct(NULL, NULL, test_cw.kl('2026-12-01 09:05:00'));
 ASSERT NOT test_cw.feasible(c,'2026-12-01 05:00:00');
 c:=test_cw.make_direct(NULL, NULL, test_cw.kl('2026-12-01 13:00:00'));
 ASSERT test_cw.feasible(c,'2026-12-01 05:00:00');
 INSERT INTO pass(name) VALUES ('B10 listing_expires_at 09:05 refused; 13:00 accepted');
END $t$;

-- B11-B18 community hub batch ----------------------------------------------------------
DO $t$ DECLARE l uuid:=test_cw.make_batch(); BEGIN
 PERFORM test_cw.set_hours('{"tue":[{"open":"10:00","close":"17:00"}]}');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 00:00:00'), 'hub midnight';
 INSERT INTO pass(name) VALUES ('B11 hub open 10:00-17:00, claimed at midnight (lease ends 06:00) refused');
 -- 15 min hub service + 15 min margin: lease end must be after 10:30.
 ASSERT NOT test_cw.feasible(l,'2026-12-01 04:29:59');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 04:30:00');
 ASSERT test_cw.feasible(l,'2026-12-01 04:30:01');
 ASSERT test_cw.window_start(l,'2026-12-01 04:30:01')=test_cw.kl('2026-12-01 10:00:00');
 INSERT INTO pass(name) VALUES ('B12 hub closed at claim but opening within the lease: 04:30:00 refused, 04:30:01 accepted (window 10:00)');
 ASSERT test_cw.feasible(l,'2026-12-01 16:45:00');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 16:45:01');
 INSERT INTO pass(name) VALUES ('B13 hub closing: 16:45:00 accepted (15 min ends 17:00), 16:45:01 refused');
 PERFORM test_cw.set_hours('{"thu":[{"open":"10:00","close":"17:00"}]}');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 12:00:00'), 'closed all lease';
 ASSERT NOT test_cw.feasible(l,'2026-12-02 06:00:00'), 'wed';
 INSERT INTO pass(name) VALUES ('B14 hub closed throughout the lease (open Thursdays only) refused');
 PERFORM test_cw.set_hours('{"wed":[{"open":"00:00","close":"02:00"}]}');
 ASSERT test_cw.feasible(l,'2026-12-01 20:00:00'), 'opens after midnight';
 ASSERT test_cw.window_start(l,'2026-12-01 20:00:00')=test_cw.kl('2026-12-02 00:00:00');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 18:30:00'), 'lease ends 00:30';
 INSERT INTO pass(name) VALUES ('B15 midnight crossing: Tue 20:00 claim accepted for Wed 00:00 opening; Tue 18:30 refused');
 PERFORM test_cw.set_hours('{"tue":[{"open":"08:00","close":"09:00"},{"open":"13:00","close":"14:00"}]}');
 ASSERT test_cw.feasible(l,'2026-12-01 08:50:00');
 ASSERT test_cw.window_start(l,'2026-12-01 08:50:00')=test_cw.kl('2026-12-01 13:00:00');
 ASSERT test_cw.window_start(l,'2026-12-01 08:40:00')=test_cw.kl('2026-12-01 08:40:00');
 INSERT INTO pass(name) VALUES ('B16 split hours: 10 min left in the first interval skips to 13:00; 20 min left uses the first');
 PERFORM test_cw.set_hours('{"tue":[{"open":"22:00","close":"24:00"}]}');
 ASSERT test_cw.feasible(l,'2026-12-01 23:45:00');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 23:45:01');
 INSERT INTO pass(name) VALUES ('B17 24:00 close: 23:45:00 accepted, 23:45:01 refused');
 PERFORM test_cw.set_hours('{}');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 12:00:00');
 PERFORM test_cw.set_hours('{"tue":[{"open":"25:00","close":"26:00"}]}');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 12:00:00');
 PERFORM test_cw.set_hours('{"tue":[{"open":"12:00","close":"11:00"}]}');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 10:00:00');
 PERFORM test_cw.set_hours('null');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 12:00:00');
 INSERT INTO pass(name) VALUES ('B18 missing ({}, null) and invalid hub hours fail closed');
 PERFORM test_cw.set_hours('{"tue":[{"open":"10:00","close":"17:00"}]}');
 ASSERT test_cw.feasible(l,'2026-12-01 12:00:00');
 PERFORM test_cw.set_hours('{"wed":[{"open":"10:00","close":"17:00"}]}');
 ASSERT NOT test_cw.feasible(l,'2026-12-01 12:00:00');
 INSERT INTO pass(name) VALUES ('B19 changed hub hours are read on every check (no cached hours)');
END $t$;

-- B20 the check agrees with routing admission for the same claim -------------------------
DO $t$ DECLARE l uuid:=test_cw.make_direct(); pol jsonb; w jsonb; BEGIN
 SELECT body INTO pol FROM routing_private.policies ORDER BY created_at DESC,policy_id LIMIT 1;
 ASSERT pol->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_1800';
 w:=routing_private.claim_pickup_window(l,test_cw.kl('2026-12-01 05:00:00'))->'pickup_window';
 ASSERT (w->>'service')::numeric=10 AND (w->>'end')::timestamptz=test_cw.kl('2026-12-01 11:00:00');
 INSERT INTO pass(name) VALUES ('B20 uses the active v3 policy: 10 min household service, window bounded by lease expiry');
END $t$;

-- B21 privileges --------------------------------------------------------------------------
DO $t$ BEGIN
 ASSERT NOT has_function_privilege('authenticated','routing_private.claim_pickup_window(uuid,timestamptz)','EXECUTE');
 ASSERT NOT has_function_privilege('anon','routing_private.claim_pickup_window(uuid,timestamptz)','EXECUTE');
 ASSERT has_function_privilege('authenticated','public.claim_listing(uuid,uuid)','EXECUTE');
 ASSERT NOT has_function_privilege('anon','public.claim_listing(uuid,uuid)','EXECUTE');
 ASSERT (SELECT prosecdef FROM pg_proc WHERE oid='public.claim_listing(uuid,uuid)'::regprocedure);
 INSERT INTO pass(name) VALUES ('B21 helper not executable by anon/authenticated; claim_listing grants and SECURITY DEFINER unchanged');
END $t$;

SELECT 'PASS '||name FROM pass ORDER BY n;
