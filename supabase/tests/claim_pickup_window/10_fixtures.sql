-- LOCAL TEST FIXTURES ONLY (disposable PG16 harness built from the consolidated setup).
-- Rows are inserted with session_replication_role=replica so the fixtures do not need the
-- whole donation/hub workflow; claim_listing itself then runs with every trigger enabled.
-- One test-only stub: public.geolock_ngo_listing_road_check returns ELIGIBLE (the real
-- one needs the frozen road graph, which this harness does not have).
\set ON_ERROR_STOP 1
CREATE SCHEMA IF NOT EXISTS test_cw;

CREATE OR REPLACE FUNCTION public.geolock_ngo_listing_road_check(p_ngo uuid, p_listing uuid)
 RETURNS jsonb LANGUAGE sql STABLE AS $$ SELECT jsonb_build_object('outcome','ELIGIBLE') $$;

SET session_replication_role = replica;
INSERT INTO auth.users(id,email) VALUES
 ('d0000000-0000-4000-8000-000000000001','donor@test.invalid'),
 ('a0000000-0000-4000-8000-00000000000a','ngo-a@test.invalid'),
 ('b0000000-0000-4000-8000-00000000000b','ngo-b@test.invalid'),
 ('c0000000-0000-4000-8000-00000000000c','hub@test.invalid');
INSERT INTO public.user_profiles(user_id,full_name,role) VALUES
 ('d0000000-0000-4000-8000-000000000001','Donor','DONOR'),
 ('a0000000-0000-4000-8000-00000000000a','NGO A','NGO'),
 ('b0000000-0000-4000-8000-00000000000b','NGO B','NGO'),
 ('c0000000-0000-4000-8000-00000000000c','Hub admin','HUB_ADMIN');
INSERT INTO public.donor_profiles(user_id) VALUES ('d0000000-0000-4000-8000-000000000001');
INSERT INTO public.hub_admin_profiles(user_id) VALUES ('c0000000-0000-4000-8000-00000000000c');
INSERT INTO public.ngo_profiles(user_id,ngo_name,latitude,longitude,road_node_id,location_verified_at,active_flag)
VALUES ('a0000000-0000-4000-8000-00000000000a','NGO A',3.10,101.60,'TN-NGO-A',now(),true),
       ('b0000000-0000-4000-8000-00000000000b','NGO B',3.11,101.61,'TN-NGO-B',now(),true);
INSERT INTO public.community_hubs(hub_id,admin_user_id,hub_name,address_text,latitude,longitude,road_node_id,capacity_kg,operating_hours)
VALUES ('e0000000-0000-4000-8000-0000000000e1','c0000000-0000-4000-8000-00000000000c','Test hub','Hub street',3.12,101.62,'TN-HUB',200,
        '{"mon":[{"open":"00:00","close":"24:00"}],"tue":[{"open":"00:00","close":"24:00"}],"wed":[{"open":"00:00","close":"24:00"}],
          "thu":[{"open":"00:00","close":"24:00"}],"fri":[{"open":"00:00","close":"24:00"}],"sat":[{"open":"00:00","close":"24:00"}],
          "sun":[{"open":"00:00","close":"24:00"}]}');
SET session_replication_role = origin;

-- A direct household listing, AVAILABLE, with optional availability and expiry limits.
CREATE FUNCTION test_cw.make_direct(p_avail_start timestamptz DEFAULT NULL, p_avail_end timestamptz DEFAULT NULL,
                                    p_expires timestamptz DEFAULT NULL) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE d uuid:=gen_random_uuid(); l uuid:=gen_random_uuid();
BEGIN
 SET LOCAL session_replication_role = replica;
 INSERT INTO public.donations(donation_id,donor_user_id,title,collection_path,donation_status,pickup_address,latitude,longitude,
   pickup_road_node_id,total_weight_kg,availability_start,availability_end)
 VALUES (d,'d0000000-0000-4000-8000-000000000001','Direct '||left(d::text,4),'DIRECT_PICKUP','AVAILABLE','Pickup st',3.13,101.63,
   'TN-DIRECT',12,p_avail_start,p_avail_end);
 INSERT INTO public.listings(listing_id,source_type,donation_id,listing_status,listing_weight_kg,pickup_latitude,pickup_longitude,
   pickup_road_node_id,listing_expires_at)
 VALUES (l,'DIRECT_DONATION',d,'AVAILABLE',12,3.13,101.63,'TN-DIRECT',p_expires);
 RETURN l;
END $$;

-- A published hub-batch listing of one BATCHED donation at the test hub.
CREATE FUNCTION test_cw.make_batch() RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE d uuid:=gen_random_uuid(); b uuid:=gen_random_uuid(); l uuid:=gen_random_uuid();
 h uuid:='e0000000-0000-4000-8000-0000000000e1';
BEGIN
 SET LOCAL session_replication_role = replica;
 INSERT INTO public.donations(donation_id,donor_user_id,title,collection_path,donation_status,total_weight_kg)
 VALUES (d,'d0000000-0000-4000-8000-000000000001','Batched '||left(d::text,4),'HUB_COLLECTION','BATCHED',4);
 INSERT INTO public.hub_inventory(donation_id,hub_id,inventory_status) VALUES (d,h,'BATCHED');
 INSERT INTO public.hub_batches(batch_id,hub_id,created_by,batch_status,batch_weight_kg,batch_donation_count)
 VALUES (b,h,'c0000000-0000-4000-8000-00000000000c','PUBLISHED',4,1);
 INSERT INTO public.hub_batch_members(batch_id,hub_id,donation_id,membership_status) VALUES (b,h,d,'ACTIVE');
 INSERT INTO public.listings(listing_id,source_type,batch_id,listing_status,listing_weight_kg,pickup_latitude,pickup_longitude,
   pickup_road_node_id)
 VALUES (l,'HUB_BATCH',b,'AVAILABLE',4,3.12,101.62,'TN-HUB');
 RETURN l;
END $$;

CREATE FUNCTION test_cw.set_hours(p_hours jsonb) RETURNS void LANGUAGE sql AS $$
 UPDATE public.community_hubs SET operating_hours=p_hours WHERE hub_id='e0000000-0000-4000-8000-0000000000e1' $$;

-- Kuala Lumpur wall-clock time -> timestamptz.
CREATE FUNCTION test_cw.kl(p text) RETURNS timestamptz LANGUAGE sql IMMUTABLE AS
 $$ SELECT (p::timestamp) AT TIME ZONE 'Asia/Kuala_Lumpur' $$;

CREATE FUNCTION test_cw.feasible(p_listing uuid, p_at text) RETURNS boolean LANGUAGE sql AS
 $$ SELECT (routing_private.claim_pickup_window(p_listing,test_cw.kl(p_at))->>'feasible')::boolean $$;
CREATE FUNCTION test_cw.window_start(p_listing uuid, p_at text) RETURNS timestamptz LANGUAGE sql AS
 $$ SELECT (routing_private.claim_pickup_window(p_listing,test_cw.kl(p_at))->'pickup_window'->>'start')::timestamptz $$;

-- Session helpers for the concurrency tests (test schema only).
CREATE FUNCTION test_cw.claim_as(p_ngo uuid, p_listing uuid, p_request uuid DEFAULT gen_random_uuid()) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE r jsonb; BEGIN
 PERFORM set_config('request.jwt.claim.sub',p_ngo::text,true);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 SET LOCAL ROLE authenticated;
 r:=public.claim_listing(p_listing,p_request);
 RESET ROLE;
 RETURN r;
END $$;
CREATE FUNCTION test_cw.set_rules_as_admin(p_hours jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; BEGIN
 PERFORM set_config('request.jwt.claim.sub','c0000000-0000-4000-8000-00000000000c',true);
 PERFORM set_config('request.jwt.claim.role','authenticated',true);
 SET LOCAL ROLE authenticated;
 r:=public.set_my_hub_service_rules('e0000000-0000-4000-8000-0000000000e1',
   ARRAY[(SELECT category_id FROM public.donation_categories WHERE active_flag ORDER BY category_id LIMIT 1)],p_hours);
 RESET ROLE;
 RETURN r;
END $$;
CREATE FUNCTION test_cw.always_open() RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_object_agg(d, jsonb_build_array(jsonb_build_object('open','00:00','close','24:00')))
 FROM unnest(array['mon','tue','wed','thu','fri','sat','sun']) d $$;
CREATE FUNCTION test_cw.closed_during_lease() RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object(to_char((now() AT TIME ZONE 'Asia/Kuala_Lumpur')+interval '3 days','dy'),
   jsonb_build_array(jsonb_build_object('open','10:00','close','17:00'))) $$;
