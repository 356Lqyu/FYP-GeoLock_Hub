BEGIN;
CREATE FUNCTION pg_temp.u(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS
$$ SELECT ('00000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid $$;
CREATE FUNCTION pg_temp.t(hours integer) RETURNS timestamptz LANGUAGE sql STABLE AS
$$ SELECT transaction_timestamp() - make_interval(hours => hours) $$;
CREATE FUNCTION pg_temp.check_that(ok boolean, label text) RETURNS void LANGUAGE plpgsql AS
$$ BEGIN IF ok IS DISTINCT FROM true THEN RAISE EXCEPTION '%', label; END IF; END $$;

INSERT INTO public.user_profiles(user_id, full_name, phone_number, role)
SELECT pg_temp.u(id), 'Private identity ' || id, 'Private phone', role
FROM (VALUES (1,'DONOR'),(2,'DONOR'),(3,'NGO'),(4,'NGO'),(5,'HUB_ADMIN'),(6,'HUB_ADMIN'),(7,'NGO')) v(id,role);
INSERT INTO public.donor_profiles(user_id) VALUES (pg_temp.u(1)),(pg_temp.u(2));
INSERT INTO public.ngo_profiles(user_id,ngo_name,active_flag) VALUES
  (pg_temp.u(3),'Example NGO',true),(pg_temp.u(4),'Other NGO',true),(pg_temp.u(7),'Inactive NGO',false);
INSERT INTO public.community_hubs(hub_id,admin_user_id,hub_name,address_text,latitude,longitude,capacity_kg)
VALUES (pg_temp.u(11),pg_temp.u(5),'Hub A','Private Hub address',0,0,100),
       (pg_temp.u(12),pg_temp.u(6),'Hub B','Private Hub address',0,0,100);
INSERT INTO public.donations(donation_id,donor_user_id,title,collection_path,pickup_address,created_at,updated_at)
SELECT pg_temp.u(id), pg_temp.u(owner), 'Donation ' || id, path, 'Private pickup address', pg_temp.t(22),pg_temp.t(8)
FROM (VALUES (21,1,'DIRECT_PICKUP'),(22,1,'HUB_COLLECTION'),(23,2,'HUB_COLLECTION'),
  (24,2,'DIRECT_PICKUP'),(25,1,'HUB_COLLECTION')) v(id,owner,path);
INSERT INTO public.hub_batches(batch_id,hub_id,batch_status,created_by,published_at)
VALUES (pg_temp.u(31),pg_temp.u(11),'COLLECTED',pg_temp.u(5),pg_temp.t(18)),
       (pg_temp.u(32),pg_temp.u(12),'PUBLISHED',pg_temp.u(6),pg_temp.t(18));
INSERT INTO public.hub_batch_members(batch_id,hub_id,donation_id,added_at)
VALUES (pg_temp.u(31),pg_temp.u(11),pg_temp.u(22),pg_temp.t(19)),
       (pg_temp.u(32),pg_temp.u(12),pg_temp.u(23),pg_temp.t(19));
INSERT INTO public.listings(listing_id,source_type,donation_id,batch_id,listing_weight_kg,pickup_latitude,pickup_longitude)
VALUES (pg_temp.u(41),'DIRECT_DONATION',pg_temp.u(21),NULL,10,0,0),
       (pg_temp.u(42),'HUB_BATCH',NULL,pg_temp.u(31),10,0,0),
       (pg_temp.u(43),'DIRECT_DONATION',pg_temp.u(24),NULL,10,0,0);
INSERT INTO public.donation_claims(claim_id,listing_id,ngo_user_id,request_id,claim_status,claimed_at,closed_at,close_reason)
SELECT pg_temp.u(id), pg_temp.u(listing), pg_temp.u(ngo), pg_temp.u(id+200), status, pg_temp.t(claimed), pg_temp.t(closed), reason
FROM (VALUES (51,41,3,'RELEASED',16,13,'EXPIRED_SAFE_RELEASE'),
  (52,41,3,'RELEASED',12,11,'NGO_CANCELLED'),
  (53,41,3,'ACTIVE',9,NULL,NULL),(54,42,3,'COMPLETED',15,5,NULL),
  (55,42,3,'EXPIRED',17,16,NULL),(56,43,4,'RECONCILIATION_REQUIRED',15,NULL,NULL)) v(id,listing,ngo,status,claimed,closed,reason);
INSERT INTO public.claim_leases(claim_id,issued_at,expires_at)
VALUES (pg_temp.u(53),pg_temp.t(9),pg_temp.t(7));
INSERT INTO public.hub_reservations(reservation_id,donation_id,hub_id,reserved_weight_kg,reservation_status,reserved_at,expires_at)
VALUES (pg_temp.u(61),pg_temp.u(22),pg_temp.u(11),10,'CONSUMED',pg_temp.t(21),pg_temp.t(17)),
       (pg_temp.u(62),pg_temp.u(25),pg_temp.u(11),10,'EXPIRED',pg_temp.t(20),pg_temp.t(17)),
       (pg_temp.u(63),pg_temp.u(25),pg_temp.u(11),10,'RELEASED',pg_temp.t(15),pg_temp.t(10)),
       (pg_temp.u(64),pg_temp.u(23),pg_temp.u(12),10,'ACTIVE',pg_temp.t(5),pg_temp.t(-3));
INSERT INTO public.hub_receipts(receipt_id,reservation_id,donation_id,hub_id,received_by,received_weight_kg,received_at)
VALUES (pg_temp.u(65),pg_temp.u(61),pg_temp.u(22),pg_temp.u(11),pg_temp.u(5),10,pg_temp.t(20));
INSERT INTO public.claim_reconciliation_cases(case_id,claim_id,listing_id,donation_id,source_type,case_status,opened_at,resolved_at)
VALUES (pg_temp.u(71),pg_temp.u(52),pg_temp.u(41),pg_temp.u(21),'DIRECT_DONATION','RESOLVED_RELEASED',pg_temp.t(12),pg_temp.t(11)),
       (pg_temp.u(72),pg_temp.u(54),pg_temp.u(42),NULL,'HUB_BATCH','RESOLVED_COLLECTED',pg_temp.t(6),pg_temp.t(5)),
       (pg_temp.u(73),pg_temp.u(56),pg_temp.u(43),pg_temp.u(24),'DIRECT_DONATION','OPEN',pg_temp.t(10),NULL);
INSERT INTO public.claim_reconciliation_evidence(request_id,case_id,actor_user_id,handover_confirmed,response,submitted_at)
SELECT pg_temp.u(id), pg_temp.u(c), pg_temp.u(actor), true, '{"private":"Private answer"}', pg_temp.t(at)
FROM (VALUES (81,71,3,11),(82,71,3,11),(83,71,1,11),(84,72,5,5),(85,72,3,5),
             (86,71,4,11),(87,73,2,9)) v(id,c,actor,at);
INSERT INTO public.audit_events(entity_type,entity_id,event_type,outcome,occurred_at)
VALUES ('CLAIM',pg_temp.u(54),'START_PICKUP','SUCCESS',pg_temp.t(7)),
       ('CLAIM',pg_temp.u(54),'START_PICKUP','SUCCESS',pg_temp.t(7)),
       ('CLAIM',pg_temp.u(53),'START_PICKUP','REJECTED',pg_temp.t(6)),
       ('DONATION',pg_temp.u(25),'CANCEL_HUB_BOOKING','SUCCESS',pg_temp.t(12));
INSERT INTO public.pickup_routes(route_id,ngo_user_id,vehicle_id,route_status,authorised_at)
VALUES (pg_temp.u(91),pg_temp.u(3),pg_temp.u(90),'COMPLETED',pg_temp.t(8)),
       (pg_temp.u(92),pg_temp.u(3),pg_temp.u(90),'VALIDATED',NULL),
       (pg_temp.u(93),pg_temp.u(4),pg_temp.u(90),'AUTHORISED',pg_temp.t(8)),
       (pg_temp.u(94),pg_temp.u(3),pg_temp.u(90),'CANCELLED',pg_temp.t(8));
INSERT INTO routing_private.candidates(candidate_id,request_id,snapshot_id,body,digest)
VALUES (pg_temp.u(95),pg_temp.u(96),pg_temp.u(97),'{}','only a candidate'),
       (pg_temp.u(98),pg_temp.u(99),pg_temp.u(97),'{}','committed');
INSERT INTO routing_private.bindings(route_id,candidate_id,ngo_id,vehicle_id,vehicle_version,plan,departure_at,started_at,closed_at)
VALUES (pg_temp.u(91),pg_temp.u(98),pg_temp.u(3),pg_temp.u(90),1,'{}',pg_temp.t(8),pg_temp.t(7),pg_temp.t(4)),
       (pg_temp.u(93),pg_temp.u(98),pg_temp.u(4),pg_temp.u(90),1,'{}',pg_temp.t(8),NULL,NULL),
       (pg_temp.u(94),pg_temp.u(98),pg_temp.u(3),pg_temp.u(90),1,'{}',pg_temp.t(8),NULL,pg_temp.t(3));
INSERT INTO public.pickup_tasks(task_id,claim_id,listing_id,ngo_user_id,pickup_road_node_id,load_kg)
VALUES (pg_temp.u(101),pg_temp.u(54),pg_temp.u(42),pg_temp.u(3),'fixture',10);
INSERT INTO routing_private.items(route_id,task_id,ordinal,observation_digest,planned_xid,consumed_at)
VALUES (pg_temp.u(91),pg_temp.u(101),1,'fixture',pg_current_xact_id(),pg_temp.t(7));
