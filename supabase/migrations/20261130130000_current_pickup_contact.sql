-- GeoLock Hub: contact for the NGO's current pickup (local implementation, not deployed).
--
-- New owner-scoped, read-only RPC public.get_my_current_pickup_contact(p_route, p_task).
-- It returns the contact for the stop the NGO is collecting right now, and nothing for any
-- other stop:
--   DIRECT_DONATION: the donor's user_profiles.full_name and phone_number;
--   HUB_BATCH: community_hubs.hub_name and the hub's registered phone, which
--     register_my_hub stores as the hub admin's user_profiles.phone_number. Constituent
--     donors of a batch are never read.
-- Authority (all server-side, mirroring the route read get_my_authorized_route and the
-- existing private-location gate routing_private.coord_location_allowed):
--   * signed in, active NGO profile;
--   * the route's binding belongs to the caller, is open and started; the route is
--     IN_PROGRESS with the same vehicle, validation reference and validated candidate;
--   * the task is on that route, dispatched, not collected, released, detached or
--     deferred, is DISPATCHED, belongs to the caller, and is the route's current stop
--     (the earliest stop that is not collected, released or deferred);
--   * coord_location_allowed(claim): claim ACTIVE, lease ACTIVE and unexpired, listing
--     CLAIMED and unexpired, owned by the active caller;
--   * no open claim reconciliation case and no open whole-route interruption case.
-- Any failure returns PICKUP_CONTACT_UNAVAILABLE, the same for a stop of another NGO as
-- for a non-existent one. A phone number is returned only when it is a valid number after
-- the app's own normalisation (geolock_normalise_phone, ^\+?[0-9]{9,15}$); otherwise null.
-- Rollback: DROP FUNCTION public.get_my_current_pickup_contact(uuid,uuid);
BEGIN;

DO $guard$
BEGIN
  IF to_regprocedure('public.get_my_current_pickup_contact(uuid,uuid)') IS NOT NULL THEN
    RAISE EXCEPTION 'CURRENT_PICKUP_CONTACT_ALREADY_APPLIED';
  END IF;
  -- Reviewed deployed bodies (CR characters removed; NEW KLSEL stores CRLF).
  IF md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.coord_location_allowed(uuid)'::regprocedure),chr(13),''))
       <> '87ea11e221d177d8abd03fe254a9ef37'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.is_detached(uuid,uuid)'::regprocedure),chr(13),''))
       <> '291ec198df1eb2603b134c09f73ecd01'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='public.geolock_normalise_phone(text)'::regprocedure),chr(13),''))
       <> 'ad5122fc56f762591f962fb37a793dcc' THEN
    RAISE EXCEPTION 'CURRENT_PICKUP_CONTACT_UNEXPECTED_BASE: coord_location_allowed, is_detached or geolock_normalise_phone differs from the reviewed version';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns WHERE
        (table_schema='public' AND table_name='user_profiles' AND column_name IN ('user_id','full_name','phone_number'))
     OR (table_schema='public' AND table_name='community_hubs' AND column_name IN ('hub_id','hub_name','admin_user_id'))
     OR (table_schema='public' AND table_name='donations' AND column_name IN ('donation_id','donor_user_id'))
     OR (table_schema='public' AND table_name='hub_batches' AND column_name IN ('batch_id','hub_id'))
     OR (table_schema='routing_private' AND table_name='deferred_stops' AND column_name IN ('route_id','task_id'))
     OR (table_schema='resolution_private' AND table_name='cases' AND column_name IN ('route_id','status'))) <> 14 THEN
    RAISE EXCEPTION 'CURRENT_PICKUP_CONTACT_UNEXPECTED_BASE: a contact or route column is missing';
  END IF;
END $guard$;

CREATE FUNCTION public.get_my_current_pickup_contact(p_route uuid, p_task uuid)
 RETURNS TABLE(task_id uuid, source_type text, contact_name text, contact_phone text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  v_ngo uuid := auth.uid();
  v_claim uuid;
  v_listing uuid;
  v_source text;
  v_donation uuid;
  v_batch uuid;
  v_person uuid;
  v_name text;
  v_phone text;
BEGIN
  IF v_ngo IS NULL THEN
    RAISE EXCEPTION 'UNAUTHENTICATED';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.ngo_profiles n WHERE n.user_id = v_ngo AND n.active_flag) THEN
    RAISE EXCEPTION 'ACTIVE_NGO_ONLY';
  END IF;

  -- Route authority: same conditions as the route read (get_my_authorized_route), plus
  -- the route must have been started.
  -- Stop: dispatched, unresolved, not detached or deferred, and the route's current stop.
  SELECT t.claim_id, l.listing_id, l.source_type, l.donation_id, l.batch_id
    INTO v_claim, v_listing, v_source, v_donation, v_batch
    FROM routing_private.bindings b
    JOIN public.pickup_routes r ON r.route_id = b.route_id
    JOIN routing_private.items i ON i.route_id = b.route_id
    JOIN public.pickup_tasks t ON t.task_id = i.task_id
    JOIN public.listings l ON l.listing_id = t.listing_id
   WHERE b.route_id = p_route
     AND b.ngo_id = v_ngo
     AND b.closed_at IS NULL
     AND b.started_at IS NOT NULL
     AND r.ngo_user_id = v_ngo
     AND r.route_status = 'IN_PROGRESS'
     AND r.vehicle_id = b.vehicle_id
     AND r.validation_reference = b.candidate_id::text
     AND EXISTS (SELECT 1 FROM routing_private.candidates c
                   JOIN routing_private.validations v ON v.candidate_id = c.candidate_id
                   JOIN routing_private.snapshots s ON s.snapshot_id = c.snapshot_id
                  WHERE c.candidate_id = b.candidate_id AND v.candidate_digest = c.digest
                    AND r.matrix_id = s.matrix_id::text)
     AND i.task_id = p_task
     AND i.consumed_at IS NOT NULL
     AND i.collected_at IS NULL
     AND i.released_at IS NULL
     AND t.ngo_user_id = v_ngo
     AND t.task_status = 'DISPATCHED'
     AND NOT routing_private.is_detached(p_route, p_task)
     AND NOT EXISTS (SELECT 1 FROM routing_private.deferred_stops d
                      WHERE d.route_id = p_route AND d.task_id = p_task)
     AND i.ordinal = (SELECT min(x.ordinal) FROM routing_private.items x
                       WHERE x.route_id = p_route AND x.collected_at IS NULL AND x.released_at IS NULL
                         AND NOT EXISTS (SELECT 1 FROM routing_private.deferred_stops d
                                          WHERE d.route_id = x.route_id AND d.task_id = x.task_id));

  IF NOT FOUND
     -- Claim, lease and listing authority: the existing private-location gate.
     OR NOT routing_private.coord_location_allowed(v_claim)
     OR EXISTS (SELECT 1 FROM public.claim_reconciliation_cases rc
                 WHERE rc.claim_id = v_claim AND rc.case_status IN ('OPEN','MANUAL_REVIEW'))
     OR EXISTS (SELECT 1 FROM resolution_private.cases rc
                 WHERE rc.route_id = p_route AND rc.status IN ('AWAITING_EVIDENCE','MANUAL_REVIEW')) THEN
    RAISE EXCEPTION 'PICKUP_CONTACT_UNAVAILABLE';
  END IF;

  IF v_source = 'DIRECT_DONATION' THEN
    SELECT d.donor_user_id INTO v_person FROM public.donations d WHERE d.donation_id = v_donation;
    SELECT u.full_name, u.phone_number INTO v_name, v_phone FROM public.user_profiles u WHERE u.user_id = v_person;
  ELSIF v_source = 'HUB_BATCH' THEN
    -- The hub's own name and registered phone (its admin's profile). Batch members'
    -- donors are never read.
    SELECT h.hub_name, h.admin_user_id INTO v_name, v_person
      FROM public.hub_batches hb JOIN public.community_hubs h ON h.hub_id = hb.hub_id
     WHERE hb.batch_id = v_batch;
    SELECT u.phone_number INTO v_phone FROM public.user_profiles u WHERE u.user_id = v_person;
  ELSE
    RAISE EXCEPTION 'PICKUP_CONTACT_UNAVAILABLE';
  END IF;

  v_phone := public.geolock_normalise_phone(v_phone);
  RETURN QUERY SELECT p_task, v_source,
    nullif(btrim(v_name), ''),
    CASE WHEN v_phone ~ '^\+?[0-9]{9,15}$' THEN v_phone END;
END
$function$;

REVOKE ALL ON FUNCTION public.get_my_current_pickup_contact(uuid,uuid) FROM PUBLIC;
DO $g$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN
    REVOKE ALL ON FUNCTION public.get_my_current_pickup_contact(uuid,uuid) FROM anon;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN
    REVOKE ALL ON FUNCTION public.get_my_current_pickup_contact(uuid,uuid) FROM service_role;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN
    GRANT EXECUTE ON FUNCTION public.get_my_current_pickup_contact(uuid,uuid) TO authenticated;
  END IF;
END $g$;

DO $check$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon')
     AND has_function_privilege('anon','public.get_my_current_pickup_contact(uuid,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'CURRENT_PICKUP_CONTACT_GRANTS_UNEXPECTED';
  END IF;
END $check$;

COMMIT;
