-- =====================================================================================
-- GeoLock Hub - complete database setup (current NEW KLSEL backend)
-- Source of truth: NEW KLSEL Supabase project ppwmdsyoesvhgmqiaoxa, inspected READ-ONLY.
--   * Sections 1-3b: generated 2026-11-29 from a local reconstruction whose catalog fingerprint
--     equalled NEW KLSEL at that date.
--   * Section 3c and the in-place updates of eight functions in section 3: final definitions of
--     the 12 later forward migrations (20261130100000 .. 20261203100000), copied READ-ONLY from
--     the NEW KLSEL catalog on 2026-12-10.
--   Catalog comparison on 2026-12-10: every application object matches NEW KLSEL except the
--   documented items in section 0.
--
-- Contains: schemas, roles (no passwords), extensions, tables, constraints, indexes, sequences,
-- views, 284 functions/RPCs (incl. routing pickup-time rules v3/v4 and the policy guard),
-- triggers, RLS policies, grants, storage bucket + storage policies, pg_cron jobs and seed
-- configuration (coordination config, 7 donation categories, resolution and handover switches,
-- routing policies v1/v2/v3/v4 with v4 = household pickups 09:00-21:00 MYT active).
-- Does NOT contain: any user, donation, claim, route, acknowledgement or audit row; passwords,
-- keys or tokens; the road-network dataset (205,524 nodes / 454,178 edges - see
-- supabase/road_network/).
--
-- HOW TO USE (fresh Supabase project, PostgreSQL 17):
--   1. SQL Editor (role postgres): run this whole file once. It is one transaction and refuses
--      to run where GeoLock objects already exist.
--   2. Set passwords for the four LOGIN roles (section 2) in the SQL Editor - never commit them.
--   3. Import the road network and freeze the routing graph: supabase/road_network/README.md.
--   4. Bind claim eligibility to the frozen graph (section 9, template at the end of this file).
--   5. Configure Auth redirect URLs, then build the Flutter app and start the routing workers
--      (root README.md).
--   Do NOT also replay supabase/migrations/: everything up to 20261203100000 is already here.
--
-- 0. KNOWN DIFFERENCES FROM NEW KLSEL (intentional, environment-specific)
--   * routing_private.claim_eligibility_search_radius is installed UNBOUND (fails closed) because
--     it pins a frozen graph id/digest that only exists after step 3 (template in section 9).
--   * handover_private.config.activated_at is set to the time THIS file runs (NEW KLSEL:
--     2026-12-01 19:38:11 UTC, the moment migration 20261202110000 enabled acknowledgements).
--   * Platform-owned objects (auth, storage tables, realtime, vault, cron internals) are provided
--     by Supabase and are not created here.
-- =====================================================================================

BEGIN;
SET check_function_bodies = off;
SET client_min_messages = warning;
SET search_path = public, extensions;

DO $guard$ BEGIN
  IF to_regnamespace('routing_private') IS NOT NULL OR to_regclass('public.donations') IS NOT NULL
     OR to_regclass('public.road_network_nodes') IS NOT NULL THEN
    RAISE EXCEPTION 'TARGET_NOT_FRESH: GeoLock objects already exist in this database.';
  END IF;
END $guard$;

-- 1. Extensions (NEW KLSEL: postgis 3.3.7, pgrouting 3.4.1, pgcrypto 1.3, uuid-ossp 1.1, pg_cron 1.6.4)
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS postgis WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pgrouting WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;

-- 2. Application roles. LOGIN roles have NO password; set one with
--    ALTER ROLE <name> PASSWORD '<secret>'; (never store it in Git).
DO $roles$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('geolock_graph_worker','NOLOGIN INHERIT CONNECTION LIMIT -1'),('geolock_planner','NOLOGIN INHERIT CONNECTION LIMIT -1'),
    ('geolock_validator','NOLOGIN INHERIT CONNECTION LIMIT -1'),('geolock_route_resolver','NOLOGIN INHERIT CONNECTION LIMIT -1'),
    ('geolock_graph_login','LOGIN NOINHERIT CONNECTION LIMIT 5'),('geolock_planner_login','LOGIN NOINHERIT CONNECTION LIMIT 5'),
    ('geolock_validator_login','LOGIN NOINHERIT CONNECTION LIMIT 5'),('geolock_resolution_operator_login','LOGIN NOINHERIT CONNECTION LIMIT 1')) v(n,o)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r.n) THEN EXECUTE format('CREATE ROLE %I %s', r.n, r.o); END IF;
  END LOOP;
END $roles$;
GRANT geolock_graph_worker TO geolock_graph_login;
GRANT geolock_planner TO geolock_planner_login;
GRANT geolock_validator TO geolock_validator_login;
GRANT geolock_route_resolver TO geolock_resolution_operator_login;
ALTER ROLE geolock_resolution_operator_login SET search_path = 'pg_catalog';
ALTER ROLE geolock_resolution_operator_login SET default_transaction_read_only = 'on';
ALTER ROLE geolock_resolution_operator_login SET statement_timeout = '30s';
ALTER ROLE geolock_resolution_operator_login SET lock_timeout = '5s';

-- 3. Schemas, tables, constraints, indexes, sequences, views, functions, triggers, RLS policies
--    (pg_dump of the verified reconstruction; dependency-ordered; check_function_bodies off)
--
-- PostgreSQL database dump
--


-- Dumped from database version 16.15 (Ubuntu 16.15-0ubuntu0.24.04.1)
-- Dumped by pg_dump version 16.15 (Ubuntu 16.15-0ubuntu0.24.04.1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: fleet_private; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA fleet_private;


--
-- Name: SCHEMA fleet_private; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA fleet_private IS 'geolock-stage8-c1-v2:364bdf2b0f4e413ce0f43d10c56684dc';


--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--



--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--



--
-- Name: resolution_private; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA resolution_private;


--
-- Name: routing_private; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA routing_private;


--
-- Name: audit_vehicle(); Type: FUNCTION; Schema: fleet_private; Owner: -
--

CREATE FUNCTION fleet_private.audit_vehicle() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN
  IF TG_OP='UPDATE' AND NEW IS NOT DISTINCT FROM OLD THEN RETURN NEW; END IF;
  INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,outcome,details)
  VALUES(auth.uid(),CASE WHEN auth.uid() IS NULL THEN 'SYSTEM'
    ELSE coalesce((SELECT role FROM public.user_profiles WHERE user_id=auth.uid()),'SYSTEM') END,'VEHICLE',NEW.vehicle_id,
    'FLEET_'||TG_OP,'SUCCESS',jsonb_build_object('owner',NEW.ngo_user_id,'version',NEW.vehicle_version,
      'before',CASE WHEN TG_OP='UPDATE' THEN to_jsonb(OLD)-'registration_payload' ELSE NULL END,
      'after',to_jsonb(NEW)-'registration_payload'));
  RETURN NEW;
END $$;


--
-- Name: check_values(text, text, numeric, numeric, numeric, numeric); Type: FUNCTION; Schema: fleet_private; Owner: -
--

CREATE FUNCTION fleet_private.check_values(p_label text, p_type text, p_capacity numeric, p_fixed numeric, p_distance numeric, p_duration numeric) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN
  IF p_label IS NULL OR length(btrim(p_label)) NOT BETWEEN 1 AND 120
    OR p_type IS NULL OR length(btrim(p_type)) NOT BETWEEN 1 AND 80
    OR p_capacity IS NULL OR NOT(p_capacity>0 AND p_capacity<1000000000 AND p_capacity=round(p_capacity,3))
    OR p_fixed IS NULL OR NOT(p_fixed>=0 AND p_fixed<'Infinity'::numeric AND scale(p_fixed)<=2)
    OR p_distance IS NULL OR NOT(p_distance>=0 AND p_distance<'Infinity'::numeric AND scale(p_distance)<=4)
    OR p_duration IS NULL OR NOT(p_duration>0 AND p_duration<'Infinity'::numeric AND scale(p_duration)<=3)
  THEN RAISE EXCEPTION 'INVALID_VEHICLE_FIELDS'; END IF;
END $$;


--
-- Name: installation_fingerprint(); Type: FUNCTION; Schema: fleet_private; Owner: -
--

CREATE FUNCTION fleet_private.installation_fingerprint() RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT md5(jsonb_build_object(
  'tables',(SELECT jsonb_agg(jsonb_build_array(c.relname,c.relowner,c.relrowsecurity,c.relforcerowsecurity) ORDER BY c.relname)
    FROM pg_class c WHERE c.oid IN ('public.vehicles'::regclass,'public.pickup_routes'::regclass)),
  'columns',(SELECT jsonb_agg(jsonb_build_array(a.attname,format_type(a.atttypid,a.atttypmod),a.attnotnull,
      pg_get_expr(d.adbin,d.adrelid)) ORDER BY a.attnum) FROM pg_attribute a LEFT JOIN pg_attrdef d
    ON d.adrelid=a.attrelid AND d.adnum=a.attnum WHERE a.attrelid='public.vehicles'::regclass AND a.attnum>0 AND NOT a.attisdropped),
  'constraints',(SELECT jsonb_agg(jsonb_build_array(conrelid::regclass::text,conname,pg_get_constraintdef(oid),convalidated) ORDER BY conrelid,conname)
    FROM pg_constraint WHERE conrelid IN ('public.vehicles'::regclass,'public.pickup_routes'::regclass)),
  'indexes',(SELECT jsonb_agg(jsonb_build_array(indexrelid::regclass::text,pg_get_indexdef(indexrelid),indisvalid) ORDER BY indexrelid)
    FROM pg_index WHERE indrelid IN ('public.vehicles'::regclass,'public.pickup_routes'::regclass)),
  'functions',(SELECT jsonb_agg(jsonb_build_array(p.oid::regprocedure::text,p.proowner,pg_get_functiondef(p.oid)) ORDER BY p.oid)
    FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE p.prokind='f' AND (n.nspname='fleet_private'
      OR (n.nspname='public' AND p.proname IN ('register_my_vehicle','list_my_vehicles','update_my_vehicle',
        'set_my_vehicle_availability','deactivate_my_vehicle','geolock_assign_vehicle_depot')))),
  'triggers',(SELECT jsonb_agg(jsonb_build_array(tgrelid::regclass::text,tgname,pg_get_triggerdef(oid),tgenabled) ORDER BY tgrelid,tgname)
    FROM pg_trigger WHERE tgrelid IN ('public.vehicles'::regclass,'public.pickup_routes'::regclass) AND NOT tgisinternal)
 )::text);
$$;


--
-- Name: require_depot(uuid); Type: FUNCTION; Schema: fleet_private; Owner: -
--

CREATE FUNCTION fleet_private.require_depot(p_actor uuid) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE v_node text;
BEGIN
  SELECT n.road_node_id INTO v_node FROM public.ngo_profiles n
  WHERE n.user_id=p_actor AND n.active_flag AND n.location_verified_at IS NOT NULL
    AND EXISTS(SELECT 1 FROM public.road_network_nodes r JOIN public.road_network_coverage c
      ON c.network_snapshot_id=r.network_snapshot_id WHERE r.osm_node_id=fleet_private.road_node_key(n.road_node_id)
      AND r.active_flag AND c.active_flag AND c.dataset_kind='OPERATIONAL' AND c.approved_at IS NOT NULL);
  IF v_node IS NULL THEN RAISE EXCEPTION 'VERIFIED_OPERATIONAL_DEPOT_REQUIRED'; END IF;
  RETURN v_node;
END $$;


--
-- Name: require_ngo(); Type: FUNCTION; Schema: fleet_private; Owner: -
--

CREATE FUNCTION fleet_private.require_ngo() RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE v_actor uuid := auth.uid();
BEGIN
  IF v_actor IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  PERFORM 1 FROM public.ngo_profiles n JOIN public.user_profiles u ON u.user_id=n.user_id AND u.role=n.role
    WHERE n.user_id=v_actor AND n.active_flag AND n.role='NGO' FOR SHARE OF n,u;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACTIVE_NGO_PROFILE_REQUIRED'; END IF;
  RETURN v_actor;
END $$;


--
-- Name: road_node_key(text); Type: FUNCTION; Schema: fleet_private; Owner: -
--

CREATE FUNCTION fleet_private.road_node_key(p_node text) RETURNS bigint
    LANGUAGE plpgsql IMMUTABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN
  RETURN p_node::bigint;
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN RETURN NULL;
END $$;


--
-- Name: route_vehicle_guard(); Type: FUNCTION; Schema: fleet_private; Owner: -
--

CREATE FUNCTION fleet_private.route_vehicle_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE v public.vehicles%rowtype;
BEGIN
  IF current_setting('transaction_isolation')<>'read committed' THEN RAISE EXCEPTION 'FLEET_REQUIRES_READ_COMMITTED'; END IF;
  IF TG_OP='DELETE' AND OLD.route_status='ABANDONED' THEN RAISE EXCEPTION 'TERMINAL_ROUTE_HISTORY_IMMUTABLE'; END IF;
  IF TG_OP='DELETE' THEN
    IF OLD.route_status IN ('DRAFT','VALIDATED','AUTHORISED','IN_PROGRESS')
      OR EXISTS(SELECT 1 FROM public.active_task_route_assignments a WHERE a.route_id=OLD.route_id)
      OR EXISTS(SELECT 1 FROM public.pickup_route_stops s JOIN public.pickup_tasks t ON t.task_id=s.task_id
        WHERE s.route_id=OLD.route_id AND t.task_status IN ('PLANNED','DISPATCHED'))
    THEN RAISE EXCEPTION 'ACTIVE_ROUTE_DELETE_FORBIDDEN'; END IF;
    RETURN OLD;
  END IF;
  -- Lock vehicle even when leaving a protected state; fleet edits see committed release.
  IF TG_OP='UPDATE' AND ROW(NEW.vehicle_id,NEW.ngo_user_id) IS DISTINCT FROM ROW(OLD.vehicle_id,OLD.ngo_user_id)
  THEN RAISE EXCEPTION 'ROUTE_VEHICLE_BINDING_IMMUTABLE'; END IF;
  SELECT * INTO v FROM public.vehicles WHERE vehicle_id=NEW.vehicle_id FOR UPDATE;
  IF TG_OP='UPDATE' AND OLD.route_status IN ('COMPLETED','CANCELLED','STALE','ABANDONED')
    AND NEW.route_status IS DISTINCT FROM OLD.route_status
  THEN RAISE EXCEPTION 'ROUTE_TERMINAL_STATE_IMMUTABLE'; END IF;
  IF NEW.route_status IN ('COMPLETED','CANCELLED','STALE','ABANDONED') AND
    (TG_OP='INSERT' OR NEW.route_status IS DISTINCT FROM OLD.route_status) THEN
    IF EXISTS(SELECT 1 FROM public.active_task_route_assignments a WHERE a.route_id=NEW.route_id)
      OR EXISTS(SELECT 1 FROM public.pickup_route_stops s JOIN public.pickup_tasks t ON t.task_id=s.task_id
        WHERE s.route_id=NEW.route_id AND (t.task_status IN ('PLANNED','DISPATCHED')
          OR (NEW.route_status='COMPLETED' AND t.task_status<>'COLLECTED')))
    THEN RAISE EXCEPTION 'ROUTE_HAS_UNRESOLVED_ACTIVITY'; END IF;
  END IF;
  IF NEW.route_status='ABANDONED' AND NOT (EXISTS(SELECT 1 FROM resolution_private.finalizations f JOIN resolution_private.cases c USING(case_id) WHERE f.route_id=NEW.route_id AND f.transaction_id=pg_current_xact_id() AND c.status='RESOLVED') OR EXISTS(SELECT 1 FROM routing_private.mixed_route_closures m WHERE m.route_id=NEW.route_id AND m.transaction_id=pg_current_xact_id() AND m.accountability_confirmed)) THEN RAISE EXCEPTION 'RESOLUTION_FINALIZER_REQUIRED'; END IF;
  IF NEW.route_status IN ('DRAFT','VALIDATED','AUTHORISED','IN_PROGRESS') THEN
    IF v.vehicle_id IS NULL OR v.ngo_user_id IS DISTINCT FROM NEW.ngo_user_id
      OR NOT v.active_flag OR NOT v.available_for_planning
    THEN RAISE EXCEPTION 'VEHICLE_NOT_AVAILABLE'; END IF;
    IF v.depot_road_node_id IS DISTINCT FROM fleet_private.require_depot(v.ngo_user_id)
    THEN RAISE EXCEPTION 'VEHICLE_DEPOT_STALE'; END IF;
  END IF;
  RETURN NEW;
END $$;


--
-- Name: vehicle_guard(); Type: FUNCTION; Schema: fleet_private; Owner: -
--

CREATE FUNCTION fleet_private.vehicle_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN
  IF current_setting('transaction_isolation')<>'read committed' THEN
    RAISE EXCEPTION 'FLEET_REQUIRES_READ_COMMITTED'; END IF;
  IF TG_OP='DELETE' THEN RAISE EXCEPTION 'DEACTIVATE_VEHICLE_INSTEAD'; END IF;
  IF TG_OP='UPDATE' THEN
    IF NEW.vehicle_id IS DISTINCT FROM OLD.vehicle_id OR NEW.ngo_user_id IS DISTINCT FROM OLD.ngo_user_id
      OR NEW.registration_request_id IS DISTINCT FROM OLD.registration_request_id
      OR NEW.registration_payload IS DISTINCT FROM OLD.registration_payload
    THEN RAISE EXCEPTION 'IMMUTABLE_VEHICLE_IDENTITY'; END IF;
    IF NEW.vehicle_version IS DISTINCT FROM OLD.vehicle_version OR NEW.updated_at IS DISTINCT FROM OLD.updated_at
    THEN RAISE EXCEPTION 'VEHICLE_METADATA_MANAGED'; END IF;
    IF NOT OLD.active_flag AND NEW.active_flag THEN RAISE EXCEPTION 'VEHICLE_DEACTIVATED'; END IF;
    -- Preserve idle-vehicle location revocation: a cleared trusted depot disables
    -- planning. A bound nonterminal route still rejects this entire change below.
    IF NEW.depot_road_node_id IS NULL AND OLD.depot_road_node_id IS NOT NULL THEN
      NEW.available_for_planning:=false;
    END IF;
    IF ROW(NEW.vehicle_label,NEW.vehicle_type,NEW.payload_capacity_kg,NEW.fixed_cost_rm,NEW.distance_cost_rm_per_km,
      NEW.max_route_duration_min,NEW.depot_road_node_id,NEW.active_flag,NEW.available_for_planning)
      IS DISTINCT FROM ROW(OLD.vehicle_label,OLD.vehicle_type,OLD.payload_capacity_kg,OLD.fixed_cost_rm,OLD.distance_cost_rm_per_km,
      OLD.max_route_duration_min,OLD.depot_road_node_id,OLD.active_flag,OLD.available_for_planning)
      AND fleet_private.vehicle_has_hold(OLD.vehicle_id)
    THEN RAISE EXCEPTION 'VEHICLE_HAS_ACTIVE_ROUTE'; END IF;
    IF NEW IS NOT DISTINCT FROM OLD THEN RETURN OLD; END IF;
    NEW.vehicle_version:=OLD.vehicle_version+1;
  ELSE
    NEW.vehicle_version:=1;
  END IF;
  -- Existing depot trigger runs first alphabetically; never trusts a client node.
  IF NEW.available_for_planning THEN
    IF NEW.depot_road_node_id IS DISTINCT FROM fleet_private.require_depot(NEW.ngo_user_id)
    THEN RAISE EXCEPTION 'VEHICLE_DEPOT_STALE'; END IF;
    PERFORM fleet_private.check_values(NEW.vehicle_label,NEW.vehicle_type,NEW.payload_capacity_kg,
      NEW.fixed_cost_rm,NEW.distance_cost_rm_per_km,NEW.max_route_duration_min);
  END IF;
  NEW.updated_at:=clock_timestamp();
  RETURN NEW;
END $$;


--
-- Name: vehicle_has_hold(uuid); Type: FUNCTION; Schema: fleet_private; Owner: -
--

CREATE FUNCTION fleet_private.vehicle_has_hold(p_vehicle uuid) RETURNS boolean
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
  SELECT EXISTS(SELECT 1 FROM public.pickup_routes r WHERE r.vehicle_id=p_vehicle
    AND (r.route_status IN ('DRAFT','VALIDATED','AUTHORISED','IN_PROGRESS')
      OR EXISTS(SELECT 1 FROM public.active_task_route_assignments a WHERE a.route_id=r.route_id)
      OR EXISTS(SELECT 1 FROM public.pickup_route_stops s JOIN public.pickup_tasks t ON t.task_id=s.task_id
        WHERE s.route_id=r.route_id AND t.task_status IN ('PLANNED','DISPATCHED'))));
$$;


--
-- Name: add_donation_image(uuid, text, text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.add_donation_image(p_donation uuid, p_storage_path text, p_content_type text, p_size_bytes integer) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $_$
declare
  v_actor uuid:=auth.uid();
  v_d public.donations%rowtype;
  v_count integer;
  v_order smallint;
  v_image uuid;
  v_role text;
  v_actual_size bigint;
  v_actual_type text;
  v_ext text;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  select * into v_d from public.donations where donation_id=p_donation for update;
  if not found or v_d.donor_user_id<>v_actor then raise exception 'DONATION_NOT_FOUND_OR_FORBIDDEN'; end if;
  -- Adding an image does not mutate structured donation items or operational
  -- state. This compatibility RPC may append photos to older records; it cannot
  -- overwrite, reorder, or remove the existing cover.
  select count(*) into v_count from public.donation_images where donation_id=p_donation;
  if v_count>=3 then raise exception 'MAXIMUM_THREE_DONATION_PHOTOS'; end if;
  v_ext:=lower(split_part(p_storage_path,'.',array_length(string_to_array(p_storage_path,'.'),1)));
  if p_storage_path !~ ('^'||v_actor::text||'/'||p_donation::text||'/[0-9a-fA-F-]{36}[.](jpg|jpeg|png|webp)$')
     or p_content_type not in ('image/jpeg','image/png','image/webp')
     or p_size_bytes is null or p_size_bytes not between 1 and 5242880
     or (v_ext in ('jpg','jpeg') and p_content_type<>'image/jpeg')
     or (v_ext='png' and p_content_type<>'image/png')
     or (v_ext='webp' and p_content_type<>'image/webp') then raise exception 'INVALID_IMAGE_METADATA'; end if;
  select nullif(o.metadata->>'size','')::bigint,o.metadata->>'mimetype'
    into v_actual_size,v_actual_type from storage.objects o
    where o.bucket_id='geolock-donation-images' and o.name=p_storage_path;
  if not found or v_actual_size is distinct from p_size_bytes::bigint
     or v_actual_type is distinct from p_content_type then
    raise exception 'STORED_IMAGE_MISSING_OR_MISMATCHED';
  end if;
  v_order:=(v_count+1)::smallint;
  insert into public.donation_images(donation_id,owner_user_id,storage_path,content_type,size_bytes,is_primary,display_order)
  values(p_donation,v_actor,p_storage_path,p_content_type,p_size_bytes,v_order=1,v_order)
  returning image_id into v_image;
  select role into v_role from public.user_profiles where user_id=v_actor;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
    requested_state,resulting_state,outcome,details,configuration_version)
  values(v_actor,v_role,'DONATION',p_donation,'DONATION_IMAGE_ADDED','IMAGE_ATTACHED','IMAGE_ATTACHED','SUCCESS',
    jsonb_build_object('image_id',v_image,'display_order',v_order),
    (select config_version from public.coordination_config where singleton));
  return v_image;
end;
$_$;


--
-- Name: add_hub_batch_image(uuid, text, text, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.add_hub_batch_image(p_batch uuid, p_storage_path text, p_content_type text, p_size_bytes integer) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $_$
declare v_actor uuid:=auth.uid();v_image uuid;v_role text;v_ext text;v_actual_size bigint;v_actual_type text;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  if p_size_bytes is null or p_size_bytes not between 1 and 5242880
     or p_content_type not in ('image/jpeg','image/png','image/webp') then
    raise exception 'INVALID_IMAGE_METADATA';
  end if;
  v_ext:=lower(split_part(p_storage_path,'.',array_length(string_to_array(p_storage_path,'.'),1)));
  if p_storage_path !~ ('^'||v_actor::text||'/batches/'||p_batch::text||'/[0-9a-fA-F-]{36}[.](jpg|jpeg|png|webp)$')
     or (v_ext in ('jpg','jpeg') and p_content_type<>'image/jpeg')
     or (v_ext='png' and p_content_type<>'image/png')
     or (v_ext='webp' and p_content_type<>'image/webp') then
    raise exception 'INVALID_IMAGE_PATH';
  end if;
  select nullif(o.metadata->>'size','')::bigint,o.metadata->>'mimetype'
    into v_actual_size,v_actual_type from storage.objects o
    where o.bucket_id='geolock-donation-images' and o.name=p_storage_path;
  if not found or v_actual_size is distinct from p_size_bytes::bigint
     or v_actual_type is distinct from p_content_type then
    raise exception 'STORED_IMAGE_MISSING_OR_MISMATCHED';
  end if;
  if not exists(select 1 from public.hub_batches b join public.community_hubs h using(hub_id)
      where b.batch_id=p_batch and h.admin_user_id=v_actor) then
    raise exception 'BATCH_NOT_FOUND_OR_FORBIDDEN';
  end if;
  if exists(select 1 from public.hub_batch_images where batch_id=p_batch) then
    raise exception 'BATCH_PHOTO_ALREADY_SET';
  end if;
  insert into public.hub_batch_images(batch_id,owner_user_id,storage_path,content_type,size_bytes,is_primary)
  values(p_batch,v_actor,p_storage_path,p_content_type,p_size_bytes,true)
  returning image_id into v_image;
  select role into v_role from public.user_profiles where user_id=v_actor;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
    requested_state,resulting_state,outcome,details,configuration_version)
  values(v_actor,v_role,'BATCH',p_batch,'BATCH_IMAGE_ADDED','IMAGE_ATTACHED','IMAGE_ATTACHED','SUCCESS',
    jsonb_build_object('image_id',v_image,'content_type',p_content_type,'size_bytes',p_size_bytes),
    (select config_version from public.coordination_config where singleton));
  return v_image;
end;
$_$;


--
-- Name: assign_task_to_route(uuid, uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.assign_task_to_route(p_route uuid, p_task uuid, p_stop_order integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ BEGIN RAISE EXCEPTION 'VALIDATED_ROUTE_PUBLICATION_REQUIRED'; END $$;


--
-- Name: attest_routing_candidate(uuid, text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.attest_routing_candidate(p_candidate uuid, p_digest text, p_report jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE c routing_private.candidates%rowtype; old routing_private.validations%rowtype; s routing_private.snapshots%rowtype; m routing_private.matrices%rowtype; BEGIN
 PERFORM routing_private.worker('geolock_validator');
 SELECT * INTO STRICT c FROM routing_private.candidates WHERE candidate_id=p_candidate;
 SELECT * INTO STRICT s FROM routing_private.snapshots WHERE snapshot_id=c.snapshot_id;
 SELECT * INTO STRICT m FROM routing_private.matrices WHERE matrix_id=s.matrix_id;
 IF c.digest IS DISTINCT FROM p_digest OR p_report->>'candidate_digest' IS DISTINCT FROM c.digest
 OR p_report->>'snapshot_digest' IS DISTINCT FROM s.digest OR p_report->>'matrix_digest' IS DISTINCT FROM m.digest
 OR p_report->>'input_sha256' IS DISTINCT FROM c.body->'plan'->>'snapshot_sha256'
 OR p_report->>'matrix_sha256' IS DISTINCT FROM c.body->'plan'->>'matrix_sha256'
 OR p_report->>'valid' IS DISTINCT FROM 'true' OR p_report->>'feasible' IS DISTINCT FROM 'true'
 OR nullif(p_report->>'validator_build','') IS NULL THEN RAISE EXCEPTION 'TRUSTED_VALIDATION_REQUIRED'; END IF;
 SELECT * INTO old FROM routing_private.validations WHERE candidate_id=p_candidate;
 IF FOUND THEN IF old.report IS DISTINCT FROM p_report THEN RAISE EXCEPTION 'VALIDATION_CONFLICT'; END IF; RETURN; END IF;
 INSERT INTO routing_private.validations VALUES(p_candidate,p_digest,p_report,current_setting('role'),clock_timestamp());
END $$;


--
-- Name: authorize_and_start_my_route(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.authorize_and_start_my_route(p_request uuid, p_candidate uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE
  ngo uuid := fleet_private.require_ngo();
  c routing_private.candidates%rowtype;
  s routing_private.snapshots%rowtype;
  b routing_private.bindings%rowtype;
  prior routing_private.requests%rowtype;
  request_hash text;
  window_minutes numeric;
  valid_until timestamptz;
  inner_request uuid;
  auth_receipt jsonb;
  rid uuid;
  first_task uuid;
  first_claim uuid;
  receipt jsonb;
  dl jsonb;
BEGIN
  IF p_request IS NULL OR p_candidate IS NULL THEN RAISE EXCEPTION 'REQUEST_AND_CANDIDATE_REQUIRED'; END IF;
  -- Same per-NGO serialisation (advisory lock + NGO row FOR SHARE) used by
  -- authorisation, dispatch and recovery. Re-entrant inside this transaction.
  PERFORM routing_private.actor_lock(ngo);

  -- Wrapper-owned idempotency: one row per (NGO, request) holding the combined
  -- receipt. Because authorise+dispatch are atomic, a stored row proves both
  -- committed; a replay never dispatches again.
  request_hash := routing_private.hash(jsonb_build_array('AUTHORIZE_START', p_candidate));
  SELECT * INTO prior FROM routing_private.requests WHERE ngo_id = ngo AND request_id = p_request;
  IF FOUND THEN
    IF prior.operation IS DISTINCT FROM 'AUTHORIZE_START' OR prior.payload_digest IS DISTINCT FROM request_hash THEN
      RAISE EXCEPTION 'REQUEST_CONFLICT';
    END IF;
    RETURN prior.result || jsonb_build_object('replayed', true);
  END IF;

  SELECT * INTO c FROM routing_private.candidates WHERE candidate_id = p_candidate;
  IF NOT FOUND THEN RAISE EXCEPTION 'CANDIDATE_NOT_FOUND'; END IF;
  SELECT * INTO STRICT s FROM routing_private.snapshots WHERE snapshot_id = c.snapshot_id;
  IF s.ngo_id IS DISTINCT FROM ngo THEN RAISE EXCEPTION 'NOT_SNAPSHOT_OWNER'; END IF;

  -- Phase 1: exactly one vehicle route per candidate.
  IF coalesce(jsonb_array_length(c.body -> 'plan' -> 'routes'), 0) <> 1 THEN
    RAISE EXCEPTION 'ONE_VEHICLE_ROUTE_REQUIRED';
  END IF;

  -- Candidate validity window, measured with authoritative database time.
  window_minutes := coalesce((s.body -> 'policy' ->> 'candidate_validity_minutes')::numeric, 60);
  valid_until := s.cutoff + make_interval(secs => (window_minutes * 60)::double precision);
  IF clock_timestamp() > valid_until THEN RAISE EXCEPTION 'CANDIDATE_EXPIRED'; END IF;
  -- Phase 2: the effective latest start is the earliest of the validity window
  -- and the latest departure that still meets every served stop's service
  -- window, lease (+margin) and the route horizon, from the sealed schedule.
  -- The authorisation below re-checks all of them against current state.
  dl := routing_private.candidate_deadline(p_candidate);
  IF clock_timestamp() > (dl ->> 'effective_deadline')::timestamptz THEN
    RAISE EXCEPTION 'CANDIDATE_DEADLINE_PASSED' USING DETAIL = dl ->> 'deadline_reason';
  END IF;

  -- Existing protected authorisation, unchanged, departure = now (AUTO_NOW).
  -- A request ID derived from the wrapper request keeps the inner receipt
  -- distinct and deterministic.
  inner_request := (substr(md5('geolock-authorize-start-v1:' || ngo::text || ':' || p_request::text), 1, 8) || '-' ||
                    substr(md5('geolock-authorize-start-v1:' || ngo::text || ':' || p_request::text), 9, 4) || '-' ||
                    substr(md5('geolock-authorize-start-v1:' || ngo::text || ':' || p_request::text), 13, 4) || '-' ||
                    substr(md5('geolock-authorize-start-v1:' || ngo::text || ':' || p_request::text), 17, 4) || '-' ||
                    substr(md5('geolock-authorize-start-v1:' || ngo::text || ':' || p_request::text), 21, 12))::uuid;
  auth_receipt := public.authorize_my_routing_candidate(inner_request, p_candidate, NULL);

  IF jsonb_array_length(auth_receipt -> 'route_ids') IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'ONE_VEHICLE_ROUTE_REQUIRED';
  END IF;
  rid := (auth_receipt -> 'route_ids' ->> 0)::uuid;

  -- Existing protected first-stop dispatch, unchanged (lock_route →
  -- check_remaining at clock_timestamp() → single-use consumption → task
  -- DISPATCHED via task_guard → route IN_PROGRESS → donations PICKUP_IN_PROGRESS).
  SELECT i.task_id INTO STRICT first_task FROM routing_private.items i WHERE i.route_id = rid AND i.ordinal = 1;
  SELECT t.claim_id INTO STRICT first_claim FROM public.pickup_tasks t WHERE t.task_id = first_task;
  PERFORM public.start_pickup(first_claim);

  SELECT * INTO STRICT b FROM routing_private.bindings WHERE route_id = rid;
  IF b.started_at IS NULL
     OR (SELECT route_status FROM public.pickup_routes WHERE route_id = rid) IS DISTINCT FROM 'IN_PROGRESS'
     OR NOT EXISTS (SELECT 1 FROM routing_private.items i WHERE i.route_id = rid AND i.task_id = first_task
                    AND i.consumed_at IS NOT NULL AND i.dispatch_xid = pg_current_xact_id()) THEN
    RAISE EXCEPTION 'ROUTE_START_NOT_CONFIRMED';
  END IF;

  receipt := jsonb_build_object(
    'contract', 'geolock.routing-authorize-start.v1',
    'ngo_id', ngo,
    'request_id', p_request,
    'candidate_id', p_candidate,
    'snapshot_id', s.snapshot_id,
    'route_id', rid,
    'route_ids', auth_receipt -> 'route_ids',
    'route_status', 'IN_PROGRESS',
    'departure_mode', 'AUTO_NOW',
    'departure_at', b.departure_at,
    'started_at', b.started_at,
    'started_task_id', first_task,
    'started_claim_id', first_claim,
    'valid_until', valid_until,
    'effective_deadline', dl -> 'effective_deadline',
    'deadline_reason', dl -> 'deadline_reason',
    'authorization_request_id', inner_request,
    'replayed', false);
  INSERT INTO routing_private.requests(ngo_id, request_id, operation, payload_digest, result)
  VALUES (ngo, p_request, 'AUTHORIZE_START', request_hash, receipt);
  INSERT INTO public.audit_events(actor_user_id, actor_role, entity_type, entity_id, event_type, request_id, outcome, details)
  VALUES (ngo, 'NGO', 'ROUTE', rid, 'AUTHORIZE_AND_START_ROUTE', p_request, 'SUCCESS',
          jsonb_build_object('candidate_id', p_candidate, 'candidate_digest', c.digest, 'snapshot_id', s.snapshot_id,
                             'started_task_id', first_task, 'valid_until', valid_until,
                             'authorization_request_id', inner_request));
  RETURN receipt;
END
$$;


--
-- Name: authorize_my_routing_candidate(uuid, uuid, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.authorize_my_routing_candidate(p_request uuid, p_candidate uuid, p_depart_at timestamp with time zone) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE ngo uuid:=fleet_private.require_ngo(); c routing_private.candidates%rowtype; s routing_private.snapshots%rowtype;
 m routing_private.matrices%rowtype; v public.vehicles%rowtype; original jsonb; r jsonb; stop jsonb; obs jsonb; cur jsonb; win jsonb; a jsonb;
 ids uuid[]; served uuid[]:=ARRAY[]::uuid[]; vehicles uuid[]:=ARRAY[]::uuid[]; routes uuid[]:=ARRAY[]::uuid[];
 rid uuid; vid uuid; tid uuid; node text; last_node text; load numeric; km numeric; cursor_us numeric; arr numeric; start_us numeric; end_us numeric;
 nominal_cursor_us numeric; nominal_arr numeric; nominal_start_us numeric; nominal_end_us numeric; retimed_stops jsonb;
 request_hash text; prior routing_private.requests%rowtype; policy jsonb; ord integer; cutoff_end timestamptz; automatic_departure boolean := p_depart_at IS NULL; receipt jsonb; per_task boolean; lease_at timestamptz; margin_s double precision;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.pickup_tasks'::regclass AND tgname='routing_task_authority' AND tgenabled='O')
 THEN RAISE EXCEPTION 'DISPATCH_CUTOVER_REQUIRED_BEFORE_AUTHORIZATION'; END IF;
 IF p_request IS NULL THEN RAISE EXCEPTION 'REQUEST_AND_DEPARTURE_REQUIRED'; END IF;
 PERFORM routing_private.actor_lock(ngo);
 request_hash:=CASE WHEN automatic_departure THEN routing_private.hash(jsonb_build_array('AUTHORIZE_AUTO_NOW',p_candidate)) ELSE routing_private.hash(jsonb_build_array('AUTHORIZE',p_candidate,p_depart_at)) END;
 SELECT * INTO prior FROM routing_private.requests WHERE ngo_id=ngo AND request_id=p_request;
 IF FOUND THEN IF prior.payload_digest IS DISTINCT FROM request_hash THEN RAISE EXCEPTION 'REQUEST_CONFLICT'; END IF; RETURN prior.result; END IF;
 SELECT * INTO STRICT c FROM routing_private.candidates WHERE candidate_id=p_candidate;
 SELECT * INTO STRICT s FROM routing_private.snapshots WHERE snapshot_id=c.snapshot_id;
 IF s.ngo_id<>ngo THEN RAISE EXCEPTION 'NOT_SNAPSHOT_OWNER'; END IF;
 SELECT * INTO STRICT m FROM routing_private.matrices WHERE matrix_id=s.matrix_id;
 IF NOT EXISTS(SELECT 1 FROM routing_private.validations WHERE candidate_id=c.candidate_id AND candidate_digest=c.digest)
 OR c.body->'plan'->>'method' IS DISTINCT FROM 'proposed' OR c.body->'plan'->>'feasible' IS DISTINCT FROM 'true'
 OR c.body->'plan'->>'dispatch_authority_issued' IS DISTINCT FROM 'false'
 OR NOT coalesce(jsonb_array_length(c.body->'plan'->'routes') BETWEEN 1 AND 20,false)
 THEN RAISE EXCEPTION 'VALIDATED_FEASIBLE_PLAN_REQUIRED'; END IF;
 IF routing_private.ngo_observation(ngo) IS DISTINCT FROM s.body->'ngo' THEN RAISE EXCEPTION 'PLAN_STALE_NGO'; END IF;
 policy:=s.body->'policy'; per_task:=routing_private.per_task_lease(policy); margin_s:=((policy->>'dispatch_margin_minutes')::numeric*60)::double precision; cutoff_end:=s.cutoff+make_interval(secs=>((policy->>'horizon_minutes')::numeric*60)::double precision);
 IF NOT automatic_departure AND (p_depart_at<clock_timestamp() OR p_depart_at>cutoff_end) THEN RAISE EXCEPTION 'INVALID_DEPARTURE'; END IF;
 SELECT array_agg((o->'task'->>'task_id')::uuid) INTO ids FROM jsonb_array_elements(s.body->'observations') o;
 PERFORM routing_private.lock_sources(ids);
 -- Canonical vehicle ordering prevents multi-vehicle publication deadlocks.
 PERFORM 1 FROM public.vehicles WHERE vehicle_id IN(SELECT (x->>'vehicle_id')::uuid FROM jsonb_array_elements(c.body->'plan'->'routes') x) ORDER BY vehicle_id FOR UPDATE;
 IF automatic_departure THEN
  p_depart_at:=clock_timestamp();
  IF p_depart_at>cutoff_end THEN RAISE EXCEPTION 'INVALID_DEPARTURE'; END IF;
 END IF;
 FOR r IN SELECT value FROM jsonb_array_elements(c.body->'plan'->'routes') LOOP
  vid:=(r->>'vehicle_id')::uuid;
  IF vid=ANY(vehicles) THEN RAISE EXCEPTION 'DUPLICATE_VEHICLE'; END IF; vehicles:=array_append(vehicles,vid);
  SELECT * INTO STRICT v FROM public.vehicles WHERE vehicle_id=vid;
  SELECT x INTO original FROM jsonb_array_elements(s.body->'vehicles') x WHERE x->>'vehicle_id'=vid::text;
  IF original IS NULL OR original->>'vehicle_version' IS DISTINCT FROM v.vehicle_version::text OR v.ngo_user_id<>ngo
  OR NOT v.active_flag OR NOT v.available_for_planning OR fleet_private.vehicle_has_hold(vid)
  OR v.depot_road_node_id IS DISTINCT FROM fleet_private.require_depot(ngo) THEN RAISE EXCEPTION 'PLAN_STALE_VEHICLE'; END IF;
  IF r->>'ngo_id' IS DISTINCT FROM ngo::text OR r->>'start_node_id' IS DISTINCT FROM v.depot_road_node_id
   OR r->>'end_node_id' IS DISTINCT FROM v.depot_road_node_id OR (r->>'departure_us')::numeric IS DISTINCT FROM 0::numeric
   OR NOT coalesce(jsonb_array_length(r->'stops') BETWEEN 1 AND 100,false) THEN RAISE EXCEPTION 'INVALID_ROUTE_DEPOT_OR_STOPS'; END IF;
  rid:=gen_random_uuid(); load:=0; km:=0; cursor_us:=0; nominal_cursor_us:=0; retimed_stops:='[]'::jsonb; last_node:=v.depot_road_node_id; ord:=0;
  INSERT INTO public.pickup_routes(route_id,ngo_user_id,vehicle_id,route_status,matrix_id,authorised_at,validation_reference)
  VALUES(rid,ngo,vid,'DRAFT',m.matrix_id::text,clock_timestamp(),c.candidate_id::text);
  INSERT INTO routing_private.bindings(route_id,candidate_id,ngo_id,vehicle_id,vehicle_version,plan,departure_at)
  VALUES(rid,c.candidate_id,ngo,vid,v.vehicle_version,r,p_depart_at);
  FOR stop IN SELECT value FROM jsonb_array_elements(r->'stops') LOOP
   ord:=ord+1; tid:=(stop->>'task_id')::uuid;
   IF tid=ANY(served) THEN RAISE EXCEPTION 'DUPLICATE_TASK'; END IF; served:=array_append(served,tid);
   obs:=routing_private.snapshot_task(s.body,tid);
   IF obs IS NULL OR NOT routing_private.admissible(obs,ngo,s.cutoff,policy) THEN RAISE EXCEPTION 'UNAUTHORIZED_TASK'; END IF;
   PERFORM 1 FROM public.pickup_tasks WHERE task_id=tid FOR UPDATE;
   cur:=routing_private.observe_task(tid);
   IF routing_private.task_digest(cur) IS DISTINCT FROM routing_private.task_digest(obs)
    OR cur->'task'->>'task_status' IS DISTINCT FROM 'CONFIRMED'
    OR EXISTS(SELECT 1 FROM public.active_task_route_assignments WHERE task_id=tid) THEN RAISE EXCEPTION 'PLAN_STALE_TASK'; END IF;
   node:=obs->'task'->>'pickup_road_node_id'; win:=routing_private.task_window(obs,s.cutoff,policy);
   IF stop->>'road_node_id' IS DISTINCT FROM node THEN RAISE EXCEPTION 'UNAUTHORIZED_PICKUP_NODE'; END IF;
   a:=routing_private.arc(m.body,last_node,node);
   -- Solver offsets use a nominal zero departure at the snapshot cutoff.
   -- Validate those offsets first, then replay the same ordered route against
   -- the actual departure. Shifting nominal waits would count the delay twice.
   nominal_arr:=nominal_cursor_us+(a->>'minutes')::numeric*60000000;
   nominal_start_us:=greatest(nominal_arr,extract(epoch FROM ((win->>'start')::timestamptz-s.cutoff))*1000000);
   nominal_end_us:=nominal_start_us+(win->>'service')::numeric*60000000;
   arr:=cursor_us+(a->>'minutes')::numeric*60000000;
   start_us:=greatest(arr,extract(epoch FROM ((win->>'start')::timestamptz-p_depart_at))*1000000);
   end_us:=start_us+(win->>'service')::numeric*60000000;
   IF (stop->>'arrival_us')::numeric IS DISTINCT FROM nominal_arr OR (stop->>'service_start_us')::numeric IS DISTINCT FROM nominal_start_us
    OR (stop->>'departure_us')::numeric IS DISTINCT FROM nominal_end_us
    OR s.cutoff+make_interval(secs=>(nominal_end_us/1000000)::double precision)>(win->>'end')::timestamptz
    OR p_depart_at+make_interval(secs=>(end_us/1000000)::double precision)>(win->>'end')::timestamptz THEN RAISE EXCEPTION 'ROUTE_SCHEDULE_INVALID'; END IF;
   -- Phase 2: each stop's own lease must outlive its service completion plus
   -- the margin, both in the sealed nominal schedule and at the actual
   -- (backend clock) departure. Replaces the whole-route lease rule below.
   IF per_task THEN
    lease_at:=(obs->'lease'->>'expires_at')::timestamptz;
    IF s.cutoff+make_interval(secs=>(nominal_end_us/1000000)::double precision)+make_interval(secs=>margin_s)>=lease_at
     OR p_depart_at+make_interval(secs=>(end_us/1000000)::double precision)+make_interval(secs=>margin_s)>=lease_at
    THEN RAISE EXCEPTION 'STOP_LEASE_INSUFFICIENT'; END IF;
   END IF;
   retimed_stops:=retimed_stops||jsonb_build_array(stop||jsonb_build_object('arrival_us',arr,'service_start_us',start_us,'departure_us',end_us));
   load:=load+(obs->'task'->>'load_kg')::numeric; km:=km+(a->>'km')::numeric;
   IF load>v.payload_capacity_kg OR (stop->>'cumulative_load_kg')::numeric IS DISTINCT FROM load THEN RAISE EXCEPTION 'CAPACITY_VIOLATION'; END IF;
   INSERT INTO routing_private.items(route_id,task_id,ordinal,observation_digest,planned_xid) VALUES(rid,tid,ord,routing_private.task_digest(obs),pg_current_xact_id());
   INSERT INTO public.active_task_route_assignments(task_id,route_id) VALUES(tid,rid);
   INSERT INTO public.pickup_route_stops(route_id,ngo_user_id,stop_order,task_id,planned_arrival)
    VALUES(rid,ngo,ord,tid,p_depart_at+make_interval(secs=>(arr/1000000)::double precision));
   UPDATE public.pickup_tasks SET task_status='PLANNED' WHERE task_id=tid;
   cursor_us:=end_us; nominal_cursor_us:=nominal_end_us; last_node:=node;
  END LOOP;
  a:=routing_private.arc(m.body,last_node,v.depot_road_node_id); cursor_us:=cursor_us+(a->>'minutes')::numeric*60000000; km:=km+(a->>'km')::numeric;
  nominal_cursor_us:=nominal_cursor_us+(a->>'minutes')::numeric*60000000;
  IF (r->>'return_us')::numeric IS DISTINCT FROM nominal_cursor_us OR nominal_cursor_us>v.max_route_duration_min*60000000 OR cursor_us>v.max_route_duration_min*60000000
   OR p_depart_at+make_interval(secs=>(cursor_us/1000000)::double precision)>cutoff_end THEN RAISE EXCEPTION 'ROUTE_DURATION_INVALID'; END IF;
  IF NOT per_task AND EXISTS(SELECT 1 FROM routing_private.items i WHERE route_id=rid AND
    (routing_private.snapshot_task(s.body,i.task_id)->'lease'->>'expires_at')::timestamptz<=p_depart_at+make_interval(secs=>(cursor_us/1000000+(policy->>'dispatch_margin_minutes')::numeric*60)::double precision)) THEN RAISE EXCEPTION 'LEASE_TOO_SHORT'; END IF;
  UPDATE public.pickup_routes SET route_status='AUTHORISED',total_distance_km=km,total_duration_min=cursor_us/60000000 WHERE route_id=rid;
  UPDATE routing_private.bindings SET plan=r||jsonb_build_object('stops',retimed_stops,'return_us',cursor_us) WHERE route_id=rid;
  routes:=array_append(routes,rid);
 END LOOP;
 IF (policy->>'mandatory')::boolean AND EXISTS(SELECT 1 FROM jsonb_array_elements(s.body->'observations') o WHERE routing_private.admissible(o,ngo,s.cutoff,policy) AND NOT((o->'task'->>'task_id')::uuid=ANY(served))) THEN RAISE EXCEPTION 'MANDATORY_TASK_UNSERVED'; END IF;
 -- Claimed unserved IDs must equal the exact admitted-task complement.
 IF (SELECT coalesce(array_agg(x ORDER BY x),ARRAY[]::text[]) FROM jsonb_array_elements_text(c.body->'plan'->'unserved_tasks') x)
 IS DISTINCT FROM (SELECT coalesce(array_agg(o->'task'->>'task_id' ORDER BY o->'task'->>'task_id'),ARRAY[]::text[]) FROM jsonb_array_elements(s.body->'observations') o
 WHERE routing_private.admissible(o,ngo,s.cutoff,policy) AND NOT((o->'task'->>'task_id')::uuid=ANY(served))) THEN RAISE EXCEPTION 'UNSERVED_TASK_MISMATCH'; END IF;
 receipt:=jsonb_build_object('route_ids',routes,'candidate_id',p_candidate);
 IF automatic_departure THEN receipt:=receipt||jsonb_build_object('snapshot_id',s.snapshot_id,'departure_mode','AUTO_NOW','planned_departure_at',p_depart_at); END IF;
 INSERT INTO routing_private.requests VALUES(ngo,p_request,'AUTHORIZE',request_hash,receipt);
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,outcome,details)
 VALUES(ngo,'NGO','ROUTING',p_candidate,'AUTHORIZE_ROUTING','SUCCESS',jsonb_build_object('routes',routes,'candidate_digest',c.digest));
 RETURN receipt;
END $$;


--
-- Name: begin_my_routing_snapshot(uuid, uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.begin_my_routing_snapshot(p_request uuid, p_policy uuid, p_vehicle_ids uuid[] DEFAULT NULL::uuid[]) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE ngo uuid:=fleet_private.require_ngo(); old routing_private.snapshots%rowtype; raw jsonb; pol jsonb; cut timestamptz:=statement_timestamp(); id uuid;
BEGIN
 PERFORM fleet_private.require_depot(ngo);
 IF p_vehicle_ids IS NOT NULL THEN
  IF cardinality(p_vehicle_ids)>20 OR cardinality(p_vehicle_ids)<>(SELECT count(DISTINCT x) FROM unnest(p_vehicle_ids) x)
  OR EXISTS(SELECT 1 FROM unnest(p_vehicle_ids) x WHERE x IS NULL OR NOT EXISTS(SELECT 1 FROM public.vehicles v WHERE v.vehicle_id=x AND v.ngo_user_id=ngo))
  THEN RAISE EXCEPTION 'INVALID_OWNED_VEHICLE_SELECTION'; END IF;
  SELECT array_agg(x ORDER BY x) INTO p_vehicle_ids FROM unnest(p_vehicle_ids) x;
  p_vehicle_ids:=coalesce(p_vehicle_ids,ARRAY[]::uuid[]);
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-ngo:'||ngo::text,0));
 SELECT * INTO old FROM routing_private.snapshots WHERE ngo_id=ngo AND request_id=p_request;
 IF FOUND THEN IF old.policy_id IS DISTINCT FROM p_policy OR old.body->'selected_vehicle_ids' IS DISTINCT FROM coalesce(to_jsonb(p_vehicle_ids),'null'::jsonb) THEN RAISE EXCEPTION 'REQUEST_CONFLICT'; END IF; RETURN routing_private.coord_snapshot_for_client(to_jsonb(old)); END IF;
 SELECT body INTO STRICT pol FROM routing_private.policies WHERE policy_id=p_policy;
 -- A NEW snapshot must use the active policy: the newest row, exactly as get_my_routing_overview
 -- selects it. Replays of an existing request returned above, so sealed v1/v2 snapshots,
 -- their candidates and routes are unaffected.
 IF p_policy IS DISTINCT FROM (SELECT policy_id FROM routing_private.policies ORDER BY created_at DESC,policy_id LIMIT 1)
 THEN RAISE EXCEPTION 'ROUTING_POLICY_SUPERSEDED'; END IF;
 IF p_request IS NULL THEN RAISE EXCEPTION 'REQUEST_REQUIRED'; END IF;
 SELECT jsonb_build_object('ngo',routing_private.ngo_observation(ngo),'policy',pol,'selected_vehicle_ids',p_vehicle_ids,
 'observations',coalesce((SELECT jsonb_agg(routing_private.observe_task(task_id) ORDER BY task_id) FROM public.pickup_tasks WHERE ngo_user_id=ngo AND task_status='CONFIRMED'),'[]'),
 'vehicles',coalesce((SELECT jsonb_agg(to_jsonb(v)-'registration_payload' ORDER BY vehicle_id) FROM public.vehicles v WHERE ngo_user_id=ngo AND (p_vehicle_ids IS NULL OR vehicle_id=ANY(p_vehicle_ids)) AND active_flag AND available_for_planning AND NOT fleet_private.vehicle_has_hold(vehicle_id)),'[]')) INTO raw;
 IF jsonb_array_length(raw->'observations')>100 THEN RAISE EXCEPTION 'PLANNING_SCOPE_TOO_LARGE'; END IF;
 INSERT INTO routing_private.snapshots(ngo_id,request_id,policy_id,cutoff,body,digest) VALUES(ngo,p_request,p_policy,cut,raw,routing_private.hash(raw)) RETURNING snapshot_id INTO id;
 RETURN (SELECT routing_private.coord_snapshot_for_client(to_jsonb(s)) FROM routing_private.snapshots s WHERE snapshot_id=id);
END $$;


--
-- Name: can_read_geolock_batch_image(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_read_geolock_batch_image(p_path text) RETURNS boolean
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    AS $$
  select auth.uid() is not null and exists(
    select 1 from public.hub_batch_images i
    join public.hub_batches b using(batch_id)
    where i.storage_path=p_path and (
      exists(select 1 from public.community_hubs h
        where h.hub_id=b.hub_id and h.admin_user_id=auth.uid())
      or exists(
        select 1 from public.ngo_profiles n
        join public.listings l on l.batch_id=b.batch_id and l.source_type='HUB_BATCH'
        where n.user_id=auth.uid() and n.active_flag
          and n.location_verified_at is not null
          and exists(select 1 from public.donation_claims c
            left join public.claim_leases le using(claim_id)
            where c.listing_id=l.listing_id and c.ngo_user_id=auth.uid()
              and (c.claim_status in ('COMPLETED','RECONCILIATION_REQUIRED')
                or (c.claim_status='ACTIVE' and le.lease_status='ACTIVE'
                    and le.expires_at>clock_timestamp())))
          and public.geolock_road_eligible_km(n.user_id,l.listing_id) is not null
      )
      or exists(
        select 1 from public.ngo_profiles n
        join public.listings l on l.batch_id=b.batch_id and l.source_type='HUB_BATCH'
        where n.user_id=auth.uid() and n.active_flag
          and n.location_verified_at is not null
          and l.listing_status='AVAILABLE'
          and (l.listing_expires_at is null or l.listing_expires_at>clock_timestamp())
          and b.batch_status='PUBLISHED'
          and public.geolock_road_eligible_km(n.user_id,l.listing_id) is not null
      )
    )
  );
$$;


--
-- Name: can_read_geolock_donation_image(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.can_read_geolock_donation_image(p_path text) RETURNS boolean
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    AS $$
  select auth.uid() is not null and exists(
    select 1 from public.donation_images i
    join public.donations d using(donation_id)
    where i.storage_path=p_path and (
      d.donor_user_id=auth.uid()
      or exists(
        select 1 from public.ngo_profiles n
        join public.listings l on l.donation_id=d.donation_id
          and l.source_type='DIRECT_DONATION'
        where n.user_id=auth.uid() and n.active_flag
          and n.location_verified_at is not null
          and exists(select 1 from public.donation_claims c
            left join public.claim_leases le using(claim_id)
            where c.listing_id=l.listing_id and c.ngo_user_id=auth.uid()
              and (c.claim_status in ('COMPLETED','RECONCILIATION_REQUIRED')
                or (c.claim_status='ACTIVE' and le.lease_status='ACTIVE'
                    and le.expires_at>clock_timestamp())))
          and public.geolock_road_eligible_km(n.user_id,l.listing_id) is not null
      )
      or exists(
        select 1 from public.ngo_profiles n
        join public.listings l on l.donation_id=d.donation_id
          and l.source_type='DIRECT_DONATION'
        where n.user_id=auth.uid() and n.active_flag
          and n.location_verified_at is not null
          and l.listing_status='AVAILABLE'
          and (l.listing_expires_at is null or l.listing_expires_at>clock_timestamp())
          and d.donation_status='AVAILABLE'
          and public.geolock_road_eligible_km(n.user_id,l.listing_id) is not null
      )
      or exists(
        select 1 from public.ngo_profiles n
        join public.hub_batch_members m on m.donation_id=d.donation_id
          and m.membership_status='ACTIVE'
        join public.listings l on l.batch_id=m.batch_id and l.source_type='HUB_BATCH'
        join public.hub_batches b on b.batch_id=m.batch_id and b.batch_status='PUBLISHED'
        where n.user_id=auth.uid() and n.active_flag
          and n.location_verified_at is not null
          and l.listing_status='AVAILABLE'
          and (l.listing_expires_at is null or l.listing_expires_at>clock_timestamp())
          and public.geolock_road_eligible_km(n.user_id,l.listing_id) is not null
      )
      -- Preserve claimant access after a batch listing leaves AVAILABLE.
      or exists(
        select 1 from public.ngo_profiles n
        join public.coordination_config cfg on cfg.singleton
        join public.hub_batch_members m on m.donation_id=d.donation_id
          and m.membership_status='ACTIVE'
        join public.listings l on l.batch_id=m.batch_id and l.source_type='HUB_BATCH'
        join public.hub_batches b on b.batch_id=m.batch_id and b.batch_status='PUBLISHED'
        where n.user_id=auth.uid() and n.active_flag
          and n.location_verified_at is not null
          and exists(select 1 from public.donation_claims c
            left join public.claim_leases le using(claim_id)
            where c.listing_id=l.listing_id and c.ngo_user_id=auth.uid()
              and (c.claim_status in ('COMPLETED','RECONCILIATION_REQUIRED')
                or (c.claim_status='ACTIVE' and le.lease_status='ACTIVE'
                    and le.expires_at>clock_timestamp())))
          and public.geolock_road_eligible_km(n.user_id,l.listing_id) is not null
      )
      or exists(select 1 from public.hub_reservations r
        join public.community_hubs h using(hub_id)
        where r.donation_id=d.donation_id and h.admin_user_id=auth.uid()
          and r.reservation_status='ACTIVE' and r.expires_at>clock_timestamp())
      or exists(select 1 from public.hub_inventory hi
        join public.community_hubs h using(hub_id)
        where hi.donation_id=d.donation_id and h.admin_user_id=auth.uid())
    )
  );
$$;


--
-- Name: cancel_claim(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cancel_claim(p_claim uuid, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare
  v_actor uuid := auth.uid();
  v_role text;
  v_c public.donation_claims%rowtype;
  v_l public.listings%rowtype;
  v_le public.claim_leases%rowtype;
  v_t public.pickup_tasks%rowtype;
  v_req public.claim_cancellation_requests%rowtype;
  v_fingerprint text;
  v_result jsonb;
  v_reason text;
  v_safe boolean := false;
  v_version text;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  if p_claim is null or p_request is null then raise exception 'CLAIM_AND_REQUEST_REQUIRED'; end if;
  select c.* into v_c from public.donation_claims c where c.claim_id=p_claim;
  if not found or v_c.ngo_user_id is distinct from v_actor
     or not exists(select 1 from public.ngo_profiles n where n.user_id=v_actor and n.active_flag) then
    raise exception 'CLAIM_NOT_FOUND_OR_FORBIDDEN';
  end if;
  select p.role into v_role from public.user_profiles p where p.user_id=v_actor;
  v_fingerprint := v_actor::text || ':' || p_claim::text;
  insert into public.claim_cancellation_requests(request_id,claim_id,actor_user_id,request_fingerprint)
    values(p_request,p_claim,v_actor,v_fingerprint) on conflict(request_id) do nothing;
  select r.* into v_req from public.claim_cancellation_requests r
    where r.request_id=p_request for update;
  if v_req.request_fingerprint is distinct from v_fingerprint then
    insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
      request_id,claim_id,correlation_id,requested_state,resulting_state,reason_code,outcome,details)
    values(v_actor,v_role,'CLAIM',p_claim,'CANCEL_CLAIM',p_request,p_claim,p_request,
      'RELEASED',null,'IDEMPOTENCY_KEY_REUSED_WITH_DIFFERENT_PAYLOAD','REJECTED',
      jsonb_build_object('request_id',p_request));
    return jsonb_build_object('outcome','REJECTED','claim_id',p_claim,
      'reason_code','IDEMPOTENCY_KEY_REUSED_WITH_DIFFERENT_PAYLOAD');
  end if;
  if v_req.response is not null then return v_req.response; end if;

  -- Keep the deployed pickup lock prefix exactly: claim, lease, listing, task.
  select c.* into v_c from public.donation_claims c where c.claim_id=p_claim for update;
  if not found then raise exception 'CLAIM_NOT_FOUND'; end if;
  select le.* into v_le from public.claim_leases le where le.claim_id=p_claim for update;
  if not found then raise exception 'LEASE_MISSING_REQUIRES_RECONCILIATION'; end if;
  select l.* into v_l from public.listings l where l.listing_id=v_c.listing_id for update;
  if not found then raise exception 'LISTING_MISSING_REQUIRES_RECONCILIATION'; end if;
  select t.* into v_t from public.pickup_tasks t where t.claim_id=p_claim for update;

  if v_t.task_id is null then v_reason := 'PICKUP_TASK_MISSING_REQUIRES_RECONCILIATION';
  elsif not public.geolock_lock_listing_donations(v_l.listing_id,array['CLAIMED']) then
    v_reason := 'DONATION_SET_REQUIRES_RECONCILIATION';
  elsif v_c.claim_status <> 'ACTIVE' then v_reason := 'CLAIM_NOT_ACTIVE';
  elsif v_le.lease_status <> 'ACTIVE' then v_reason := 'LEASE_NOT_ACTIVE';
  elsif v_le.expires_at <= clock_timestamp() then v_reason := 'LEASE_EXPIRED_USE_RECOVERY';
  elsif v_l.listing_status <> 'CLAIMED' then v_reason := 'LISTING_NOT_CLAIMED';
  elsif v_t.task_status <> 'CONFIRMED' then v_reason := 'PICKUP_ALREADY_STARTED_OR_CLOSED';
  elsif v_l.source_type='DIRECT_DONATION' and not exists(select 1 from public.donations d
      where d.donation_id=v_l.donation_id and d.donation_status='CLAIMED') then
    v_reason := 'DONATION_STATE_REQUIRES_RECONCILIATION';
  elsif v_l.source_type='HUB_BATCH' and (
      not exists(select 1 from public.hub_batch_members m
        where m.batch_id=v_l.batch_id and m.membership_status='ACTIVE')
      or exists(select 1 from public.hub_batch_members m join public.donations d using(donation_id)
        where m.batch_id=v_l.batch_id and m.membership_status='ACTIVE' and d.donation_status<>'CLAIMED')
      or exists(select 1 from public.hub_batch_members m
        where m.batch_id=v_l.batch_id and m.membership_status='ACTIVE'
          and not exists(select 1 from public.hub_inventory hi
            where hi.donation_id=m.donation_id and hi.inventory_status='BATCHED'))) then
    v_reason := 'BATCH_CUSTODY_STATE_REQUIRES_RECONCILIATION';
  elsif exists(select 1 from public.active_task_route_assignments a where a.task_id=v_t.task_id)
     or exists(select 1 from public.pickup_route_stops s
      join public.pickup_routes r using(route_id)
      where s.task_id=v_t.task_id and r.route_status not in ('CANCELLED','STALE')) then
    v_reason := 'TASK_HAS_ROUTE_ACTIVITY';
  elsif v_l.listing_expires_at is not null and v_l.listing_expires_at <= clock_timestamp() then
    v_reason := 'LISTING_EXPIRED';
  else
    v_safe := true;
  end if;

  if v_safe then
    update public.donation_claims set claim_status='RELEASED',closed_at=clock_timestamp(),
      close_reason='NGO_CANCELLED_BEFORE_PICKUP' where claim_id=p_claim;
    update public.claim_leases set lease_status='RELEASED',closed_at=clock_timestamp(),
      release_reason='NGO_CANCELLED_BEFORE_PICKUP' where lease_id=v_le.lease_id;
    update public.pickup_tasks set task_status='STALE' where task_id=v_t.task_id;
    update public.listings set listing_status='AVAILABLE',listing_version=listing_version+1
      where listing_id=v_l.listing_id and listing_status='CLAIMED';
    perform public.geolock_transition_listing_donations(v_l.listing_id,'CLAIMED',
      case when v_l.source_type='DIRECT_DONATION' then 'AVAILABLE' else 'BATCHED' end,p_claim,p_request,'NGO_CANCELLED_BEFORE_PICKUP');
    v_reason := 'NGO_CANCELLED_BEFORE_PICKUP';
  end if;
  v_result := jsonb_build_object('outcome',case when v_safe then 'SUCCESS' else 'REJECTED' end,
    'claim_id',p_claim,'listing_id',v_c.listing_id,'reason_code',v_reason,
    'claim_status',case when v_safe then 'RELEASED' else v_c.claim_status end,
    'resulting_listing_status',case when v_safe then 'AVAILABLE' else v_l.listing_status end);
  update public.claim_cancellation_requests set response=v_result,completed_at=clock_timestamp()
    where request_id=p_request;
  select c.config_version into v_version from public.coordination_config c where c.singleton;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
    request_id,claim_id,lease_id,correlation_id,previous_state,requested_state,resulting_state,
    reason_code,outcome,software_version,configuration_version,details)
  values(v_actor,v_role,'CLAIM',p_claim,'CANCEL_CLAIM',p_request,p_claim,v_le.lease_id,
    p_request,
    v_c.claim_status,'RELEASED',case when v_safe then 'RELEASED' else v_c.claim_status end,
    v_reason,case when v_safe then 'SUCCESS' else 'REJECTED' end,
    'geolock-stage1-2026-10-19',v_version,
    jsonb_build_object('donation_id',v_l.donation_id,
      'listing_id',v_c.listing_id,'task_id',v_t.task_id));
  return v_result;
end;
$$;


--
-- Name: cancel_donation(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cancel_donation(p_donation uuid, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare
  v_actor uuid:=auth.uid(); v_actor_role text; v_owner uuid; v_path text;
  v_previous text; v_listing uuid; v_listing_status text; v_fingerprint text;
  v_request public.donation_cancellation_requests%rowtype; v_response jsonb;
  v_outcome text; v_reason text; v_result_state text;
  v_res public.hub_reservations%rowtype; v_hub public.community_hubs%rowtype;
  v_res_old_status text; v_res_new_status text;
  v_active_count integer; v_latest_res public.hub_reservations%rowtype;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  if p_request is null then raise exception 'REQUEST_ID_REQUIRED'; end if;
  if p_donation is null then raise exception 'DONATION_ID_REQUIRED'; end if;
  select p.role into v_actor_role from public.user_profiles p where p.user_id=v_actor;
  select d.donor_user_id into v_owner from public.donations d where d.donation_id=p_donation;
  if not found or v_owner is distinct from v_actor
     or not exists(select 1 from public.donor_profiles dp where dp.user_id=v_actor) then
    insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
      request_id,correlation_id,requested_state,resulting_state,reason_code,outcome,details,
      configuration_version)
    select v_actor,v_actor_role,'DONATION',p_donation,'CANCEL_DONATION',p_request,p_request,
      'CANCELLED',null,'DONATION_NOT_FOUND_OR_FORBIDDEN','REJECTED',
      jsonb_build_object('request_id',p_request),c.config_version
    from public.coordination_config c where c.singleton;
    return jsonb_build_object('outcome','REJECTED','donation_id',p_donation,
      'reason_code','DONATION_NOT_FOUND_OR_FORBIDDEN');
  end if;

  v_fingerprint:=v_actor::text||':'||p_donation::text;
  insert into public.donation_cancellation_requests(
    request_id,donor_user_id,donation_id,request_fingerprint)
  values(p_request,v_actor,p_donation,v_fingerprint)
  on conflict(request_id) do nothing;
  select * into v_request from public.donation_cancellation_requests
  where request_id=p_request for update;
  if v_request.request_fingerprint<>v_fingerprint then
    v_response:=jsonb_build_object('outcome','REJECTED','donation_id',p_donation,
      'reason_code','IDEMPOTENCY_KEY_REUSED_WITH_DIFFERENT_PAYLOAD');
    insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
      request_id,correlation_id,requested_state,resulting_state,reason_code,outcome,details,
      configuration_version)
    select v_actor,v_actor_role,'DONATION',p_donation,'CANCEL_DONATION',p_request,p_request,
      'CANCELLED',null,'IDEMPOTENCY_KEY_REUSED_WITH_DIFFERENT_PAYLOAD','REJECTED',
      jsonb_build_object('request_id',p_request),c.config_version
    from public.coordination_config c where c.singleton;
    return v_response;
  end if;
  if v_request.response is not null then return v_request.response; end if;

  -- Match direct claim lock order; HUB_COLLECTION has no direct listing row.
  select l.listing_id,l.listing_status into v_listing,v_listing_status
  from public.listings l where l.donation_id=p_donation
    and l.source_type='DIRECT_DONATION' for update;
  select d.donor_user_id,d.collection_path,d.donation_status
  into v_owner,v_path,v_previous from public.donations d
  where d.donation_id=p_donation for update;

  if not found then v_reason:='DONATION_NOT_FOUND_OR_FORBIDDEN';
  elsif v_owner is distinct from v_actor
     or not exists(select 1 from public.donor_profiles dp where dp.user_id=v_actor) then
    v_reason:='DONATION_NOT_FOUND_OR_FORBIDDEN';
  elsif v_previous='CANCELLED' then
    -- Preserve deployed semantics: successful idempotent completion.
    v_outcome:='SUCCESS'; v_reason:='ALREADY_CANCELLED';
  elsif v_previous not in ('SUBMITTED','AVAILABLE','HUB_ASSIGNED') then
    v_reason:='CANCELLATION_NOT_PERMITTED';
  elsif v_previous='AVAILABLE' and v_path is distinct from 'DIRECT_PICKUP' then
    v_reason:='DONATION_COLLECTION_PATH_INCONSISTENT';
  elsif v_previous='AVAILABLE' and v_listing is null then
    v_reason:='DIRECT_LISTING_MISSING';
  elsif v_path='HUB_COLLECTION' and v_listing is not null then
    v_reason:='DONATION_LISTING_PATH_INCONSISTENT';
  elsif exists(select 1 from public.hub_receipts where donation_id=p_donation)
     or exists(select 1 from public.hub_inventory where donation_id=p_donation)
     or exists(select 1 from public.hub_batch_members where donation_id=p_donation
               and membership_status='ACTIVE') then
    v_reason:='DONATION_HAS_PHYSICAL_CUSTODY';
  elsif exists(select 1 from public.pickup_tasks pt
     join public.donation_claims c on c.claim_id = pt.claim_id
     join public.listings l on l.listing_id = c.listing_id
    where l.source_type='DIRECT_DONATION' and l.donation_id=p_donation
      and pt.task_status in ('DISPATCHED','COLLECTED')) then
    v_reason:='PICKUP_HANDOVER_MAY_HAVE_OCCURRED';
  elsif exists(select 1 from public.donation_claims c
    join public.listings l using(listing_id)
    left join public.claim_leases le using(claim_id)
    where l.source_type='DIRECT_DONATION' and l.donation_id=p_donation
      and (c.claim_status in ('ACTIVE','RECONCILIATION_REQUIRED')
        or le.lease_status in ('ACTIVE','RECONCILIATION_REQUIRED')))
    or v_listing_status='CLAIMED' then
    v_reason:='DONATION_HAS_ACTIVE_CLAIM';
  elsif v_listing_status in ('CLOSED','CANCELLED') then
    v_reason:='LISTING_NOT_CANCELLABLE';
  elsif v_previous='HUB_ASSIGNED' and v_path is distinct from 'HUB_COLLECTION' then
    v_reason:='DONATION_COLLECTION_PATH_INCONSISTENT';
  elsif v_path is distinct from 'HUB_COLLECTION' and exists(
    select 1 from public.hub_reservations r where r.donation_id=p_donation) then
    v_reason:='DONATION_RESERVATION_PATH_INCONSISTENT';
  elsif v_previous='SUBMITTED' and v_path='HUB_COLLECTION'
      and exists(select 1 from public.hub_reservations r where r.donation_id=p_donation
          and r.reservation_status in ('ACTIVE','CONSUMED')) then
    v_reason:='HUB_RESERVATION_STATE_INCONSISTENT';
  elsif v_previous='HUB_ASSIGNED' and not exists(
    select 1 from public.hub_reservations r where r.donation_id=p_donation) then
    v_reason:='HUB_RESERVATION_HISTORY_MISSING';
  elsif v_previous='HUB_ASSIGNED' and exists(
    select 1 from public.hub_reservations r where r.donation_id=p_donation
      and r.reservation_status in ('RELEASED','CONSUMED')) then
    v_reason:='HUB_RESERVATION_HISTORY_INCONSISTENT';
  elsif v_previous='HUB_ASSIGNED' and exists(
    select 1 from public.hub_reservations r where r.donation_id=p_donation
      and r.reservation_status='EXPIRED' and r.expires_at>clock_timestamp()) then
    v_reason:='HUB_RESERVATION_HISTORY_INCONSISTENT';
  elsif v_previous='HUB_ASSIGNED' and (select count(*) from public.hub_reservations r
      where r.donation_id=p_donation and r.reservation_status='ACTIVE')>1 then
    v_reason:='MULTIPLE_ACTIVE_HUB_RESERVATIONS';
  else
    if v_path='HUB_COLLECTION' then
      select count(*) into v_active_count from public.hub_reservations
      where donation_id=p_donation and reservation_status='ACTIVE';
      select * into v_latest_res from public.hub_reservations
      where donation_id=p_donation
      order by reserved_at desc,reservation_id desc limit 1;
      if v_previous='HUB_ASSIGNED' and v_latest_res.reservation_id is null then
        v_reason:='HUB_RESERVATION_HISTORY_MISSING';
      elsif v_previous='HUB_ASSIGNED' and v_latest_res.reservation_status not in ('ACTIVE','EXPIRED') then
        v_reason:='HUB_RESERVATION_HISTORY_INCONSISTENT';
      elsif v_previous='HUB_ASSIGNED' and v_active_count=1
          and v_latest_res.reservation_status<>'ACTIVE' then
        v_reason:='HUB_RESERVATION_HISTORY_INCONSISTENT';
      elsif v_previous='HUB_ASSIGNED' and v_active_count=0
          and (v_latest_res.reservation_status<>'EXPIRED'
            or v_latest_res.expires_at>clock_timestamp()) then
        v_reason:='HUB_RESERVATION_HISTORY_INCONSISTENT';
      elsif v_latest_res.reservation_status='ACTIVE' then
        -- The donation lock serializes receipt, reassignment and cancellation.
        -- Lock the hub before the reservation, then revalidate every field.
        v_res:=v_latest_res;
        perform 1 from public.community_hubs where hub_id=v_res.hub_id for update;
        select * into v_hub from public.community_hubs where hub_id=v_res.hub_id;
        if not found then
          v_reason:='HUB_RESERVATION_HUB_MISSING';
        else
        select * into v_res from public.hub_reservations
        where reservation_id=v_res.reservation_id for update;
        if not found or v_res.donation_id<>p_donation or v_res.hub_id is distinct from v_latest_res.hub_id
            or v_res.reservation_status<>'ACTIVE' then
          v_reason:='HUB_RESERVATION_CHANGED';
        elsif v_res.expires_at<=clock_timestamp() then
          update public.hub_reservations set reservation_status='EXPIRED'
          where reservation_id=v_res.reservation_id and reservation_status='ACTIVE';
          v_res_old_status:='ACTIVE'; v_res_new_status:='EXPIRED';
        else
            update public.hub_reservations set reservation_status='RELEASED'
            where reservation_id=v_res.reservation_id and reservation_status='ACTIVE';
            v_res_old_status:='ACTIVE'; v_res_new_status:='RELEASED';
        end if;
        end if;
      end if;
    end if;
    if v_reason is not null and v_reason<>'DONOR_REQUEST' then
      v_outcome:='REJECTED';
    else
    -- A current reservation is RELEASED atomically; an expired reservation
    -- is marked EXPIRED and retained. Both are compatible with cancellation.
    v_reason:='DONOR_REQUEST';
    update public.donations set donation_status='CANCELLED'
    where donation_id=p_donation;
    if v_listing is not null and v_listing_status='AVAILABLE' then
      update public.listings set listing_status='CANCELLED',
        listing_version=listing_version+1
      where listing_id=v_listing and listing_status='AVAILABLE';
    end if;
    v_outcome:='SUCCESS';
    if v_res_old_status is not null then
      insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,
        event_type,previous_state,requested_state,resulting_state,reason_code,
        outcome,request_id,correlation_id,details,configuration_version)
      select v_actor,v_actor_role,'HUB_RESERVATION',v_res.reservation_id,
        case when v_res_new_status='EXPIRED' then 'EXPIRE_HUB_RESERVATION'
             else 'RELEASE_HUB_RESERVATION' end,
        v_res_old_status,v_res_new_status,v_res_new_status,
        case when v_res_new_status='EXPIRED' then 'RESERVATION_TIMEOUT'
             else 'DONOR_CANCELLATION' end,
        'SUCCESS',p_request,p_request,
        jsonb_build_object('donation_id',p_donation,'hub_id',v_res.hub_id),
        c.config_version
      from public.coordination_config c where c.singleton;
    end if;
    end if;
  end if;

  if v_outcome is distinct from 'SUCCESS' then v_outcome:='REJECTED'; end if;
  v_result_state:=case when v_outcome='SUCCESS' then 'CANCELLED' else v_previous end;
  v_response:=jsonb_build_object('outcome',v_outcome,'donation_id',p_donation,
    'reason_code',v_reason,'resulting_state',v_result_state);
  update public.donation_cancellation_requests set response=v_response,
    completed_at=clock_timestamp() where request_id=p_request;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
    request_id,correlation_id,previous_state,requested_state,resulting_state,
    reason_code,outcome,details,configuration_version)
  select v_actor,v_actor_role,'DONATION',p_donation,'CANCEL_DONATION',p_request,p_request,
    v_previous,'CANCELLED',v_result_state,v_reason,v_outcome,
    jsonb_build_object('request_id',p_request,
      'reservation_id',case when v_res.reservation_id is null then null
        else v_res.reservation_id end,
      'reservation_result',v_res_new_status),c.config_version
  from public.coordination_config c where c.singleton;
  return v_response;
end;
$$;


--
-- Name: cancel_my_unstarted_route(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cancel_my_unstarted_route(p_route uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE b routing_private.bindings%rowtype; all_released boolean; BEGIN
 b:=routing_private.lock_route(p_route,false);
 IF b.closed_at IS NOT NULL THEN IF (SELECT route_status FROM public.pickup_routes WHERE route_id=p_route)<>'CANCELLED' THEN RAISE EXCEPTION 'ROUTE_NOT_CANCELLED'; END IF; RETURN; END IF;
 IF NOT routing_private.coord_can_cancel(p_route) THEN RAISE EXCEPTION 'UNSTARTED_ROUTE_NOT_SAFELY_CANCELLABLE'; END IF;
 all_released:=routing_private.can_cancel_released_unstarted(p_route);
 IF NOT all_released THEN
  INSERT INTO routing_private.cancelled_stop_history(route_id,task_id,ngo_id,stop_order,original_stop) SELECT route_id,task_id,ngo_user_id,stop_order,to_jsonb(s) FROM public.pickup_route_stops s WHERE route_id=p_route;
  DELETE FROM public.pickup_route_stops WHERE route_id=p_route;
  DELETE FROM public.active_task_route_assignments WHERE route_id=p_route;
  UPDATE routing_private.items SET release_xid=pg_current_xact_id() WHERE route_id=p_route AND released_at IS NULL;
  UPDATE public.pickup_tasks SET task_status='CONFIRMED' WHERE task_id IN(SELECT task_id FROM routing_private.items WHERE route_id=p_route AND released_at IS NULL);
  UPDATE routing_private.items SET released_at=clock_timestamp() WHERE route_id=p_route AND released_at IS NULL;
 END IF;
 UPDATE public.pickup_routes SET route_status='CANCELLED' WHERE route_id=p_route;
 UPDATE routing_private.bindings SET closed_at=clock_timestamp() WHERE route_id=p_route;
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,reason_code,outcome,details)
 VALUES(auth.uid(),'NGO','ROUTE',p_route,'CANCEL_UNSTARTED_ROUTE',CASE WHEN all_released THEN 'ALL_MEMBERS_RELEASED_NO_COLLECTION' ELSE 'UNSTARTED_SAFE_CANCELLATION' END,'SUCCESS',jsonb_build_object('cancellation_outcome',CASE WHEN all_released THEN 'NO_COLLECTION' ELSE 'UNSTARTED_PLAN_CANCELLED' END,'terminal_tasks_preserved',true,'depot_return_required',false));
END $$;


--
-- Name: check_hub_batch(uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.check_hub_batch(p_hub uuid, p_donation_ids uuid[]) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare
  v_h public.community_hubs%rowtype; v_cfg public.coordination_config%rowtype;
  v_ids uuid[] := coalesce(p_donation_ids, '{}'); v_count integer; v_weight numeric;
  v_cats uuid[]; v_cat_name text; v_problems jsonb := '[]'::jsonb; v_warnings jsonb := '[]'::jsonb;
  r record; v_older integer;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select * into v_h from public.community_hubs where hub_id = p_hub;
  if not found or v_h.admin_user_id is distinct from auth.uid() then
    raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN';
  end if;
  select * into v_cfg from public.coordination_config where singleton;
  select count(distinct x) into v_count from unnest(v_ids) x;

  if not v_h.active_flag then
    v_problems := v_problems || jsonb_build_object('code', 'HUB_INACTIVE',
      'message', 'This hub is inactive.');
  end if;
  if v_count <> cardinality(v_ids) then
    v_problems := v_problems || jsonb_build_object('code', 'DUPLICATE_DONATION',
      'message', 'A donation is selected more than once.');
  end if;
  if v_count < v_cfg.batch_min_donations or v_count > v_cfg.batch_max_donations then
    v_problems := v_problems || jsonb_build_object('code', 'INVALID_BATCH_COUNT',
      'message', format('A batch needs %s to %s donations; %s selected.',
                        v_cfg.batch_min_donations, v_cfg.batch_max_donations, v_count));
  end if;
  for r in
    select x as donation_id, d.title, d.donation_status, hi.hub_id, hi.inventory_status,
      exists (select 1 from public.hub_batch_members m
              where m.donation_id = x and m.membership_status = 'ACTIVE') as in_batch,
      (select count(distinct di.category_id) from public.donation_items di where di.donation_id = x) as n_cat
    from (select distinct unnest(v_ids) as x) s
    left join public.donations d on d.donation_id = s.x
    left join public.hub_inventory hi on hi.donation_id = s.x
  loop
    if r.hub_id is distinct from p_hub or r.inventory_status is distinct from 'STORED'
       or r.donation_status is distinct from 'AT_HUB' then
      v_problems := v_problems || jsonb_build_object('code', 'DONATION_NOT_STORED_AT_HUB',
        'donation_id', r.donation_id,
        'message', format('%s is not stored at this hub.', coalesce(r.title, 'A donation')));
    elsif r.in_batch then
      v_problems := v_problems || jsonb_build_object('code', 'DONATION_ALREADY_BATCHED',
        'donation_id', r.donation_id, 'message', format('%s is already in a batch.', r.title));
    end if;
    if r.n_cat > 1 then
      v_problems := v_problems || jsonb_build_object('code', 'MIXED_CATEGORY_DONATION',
        'donation_id', r.donation_id,
        'message', format('%s has items of more than one category.', r.title));
    end if;
  end loop;

  select array_agg(distinct di.category_id) into v_cats
  from public.donation_items di where di.donation_id = any(v_ids);
  if cardinality(v_cats) > 1 then
    v_problems := v_problems || jsonb_build_object('code', 'BATCH_CATEGORY_INCOMPATIBLE',
      'message', 'All donations in a batch must be the same category.');
  elsif cardinality(v_cats) = 1 then
    select category_name into v_cat_name from public.donation_categories where category_id = v_cats[1];
  end if;
  select coalesce(sum(hr.received_weight_kg), 0) into v_weight
  from public.hub_receipts hr where hr.donation_id = any(v_ids);
  if v_weight > v_cfg.batch_max_weight_kg then
    v_problems := v_problems || jsonb_build_object('code', 'BATCH_WEIGHT_EXCEEDED',
      'message', format('Total %s kg is over the %s kg batch limit.',
                        round(v_weight, 2), v_cfg.batch_max_weight_kg));
  end if;

  -- Warning only (report Algorithm 5 prefers the oldest stored donations first).
  if cardinality(v_cats) = 1 then
    select count(*) into v_older
    from public.hub_inventory hi join public.hub_receipts hr using (donation_id)
    where hi.hub_id = p_hub and hi.inventory_status = 'STORED'
      and hi.donation_id <> all(v_ids)
      and not exists (select 1 from public.donation_items di
                      where di.donation_id = hi.donation_id and di.category_id <> v_cats[1])
      and hr.received_at < (select min(hr2.received_at) from public.hub_receipts hr2
                            where hr2.donation_id = any(v_ids));
    if v_older > 0 then
      v_warnings := v_warnings || jsonb_build_object('code', 'OLDER_DONATIONS_WAITING',
        'message', format('%s older %s donation(s) at this hub are not selected.', v_older, v_cat_name));
    end if;
  end if;

  return jsonb_build_object(
    'ok', jsonb_array_length(v_problems) = 0,
    'donation_count', v_count, 'total_weight_kg', round(v_weight, 3),
    'category_id', case when cardinality(v_cats) = 1 then v_cats[1] end,
    'category_name', v_cat_name,
    'min_donations', v_cfg.batch_min_donations, 'max_donations', v_cfg.batch_max_donations,
    'max_weight_kg', v_cfg.batch_max_weight_kg,
    'problems', v_problems, 'warnings', v_warnings);
end $$;


--
-- Name: claim_listing(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.claim_listing(p_listing uuid, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    AS $$
declare
  v_actor uuid:=auth.uid(); v_ngo public.ngo_profiles%rowtype;
  v_req public.claim_requests%rowtype; v_l public.listings%rowtype;
  v_digest text; v_reason text; v_claim uuid; v_lease uuid; v_mins integer;
  v_success boolean:=false; v_outcome text;
  v_configuration text; v_sqlstate text; v_failure uuid; v_error_message text;
  v_failure_reason text;
  v_transaction text:=pg_current_xact_id()::text;
  v_software constant text:='geolock-claim-audit-v1';
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  select * into v_ngo from public.ngo_profiles
   where user_id=v_actor and active_flag for share;
  if not found then raise exception 'ACTIVE_NGO_ONLY'; end if;
  if p_request is null or p_listing is null then raise exception 'REQUEST_AND_LISTING_REQUIRED'; end if;

  -- Serialize identical authenticated request keys, including failed retries.
  -- Actor derives from auth.uid(), never from a client-supplied NGO identity.
  perform pg_advisory_xact_lock(hashtextextended('claim-request:'||v_actor::text||':'||p_request::text,0));
  begin -- Claim subtransaction: all original claim writes/audits roll back on error.
  v_digest:=md5(p_listing::text||':'||v_actor::text);
  insert into public.claim_requests(request_id,listing_id,ngo_user_id,request_digest)
  values(p_request,p_listing,v_actor,v_digest) on conflict(request_id) do nothing;
  select * into v_req from public.claim_requests where request_id=p_request for update;
  if v_req.request_digest<>v_digest or v_req.listing_id<>p_listing or v_req.ngo_user_id<>v_actor then
    raise exception 'IDEMPOTENCY_KEY_REUSED_WITH_DIFFERENT_PAYLOAD';
  end if;
  if v_req.outcome is not null then
    return jsonb_build_object('outcome',v_req.outcome,'claim_id',v_req.result_claim_id,
      'reason_code',v_req.reason_code,'replayed',true);
  end if;
  select config_version into v_configuration from public.coordination_config where singleton;
  if v_configuration is null then raise exception 'CLAIM_CONFIGURATION_NOT_AVAILABLE'; end if;
  select * into v_l from public.listings where listing_id=p_listing for no key update;
  if not found then v_reason:='LISTING_NOT_FOUND';
  elsif v_l.listing_status<>'AVAILABLE' then v_reason:='CLAIM_CONFLICT';
  elsif v_l.listing_expires_at is not null and v_l.listing_expires_at<=clock_timestamp() then v_reason:='LISTING_EXPIRED';
  elsif v_ngo.location_verified_at is null or v_ngo.road_node_id is null then v_reason:='ELIGIBILITY_UNDETERMINED';
  elsif public.geolock_ngo_listing_road_check(v_actor,p_listing)->>'outcome'<>'ELIGIBLE'
    then v_reason:=public.geolock_ngo_listing_road_check(v_actor,p_listing)->>'outcome';
  elsif v_l.source_type='DIRECT_DONATION' and not exists(
    select 1 from public.donations d where d.donation_id=v_l.donation_id and d.donation_status='AVAILABLE')
    then v_reason:='DONATION_NOT_READY';
  elsif v_l.source_type='HUB_BATCH' and not exists(
    select 1 from public.hub_batches b where b.batch_id=v_l.batch_id and b.batch_status='PUBLISHED')
    then v_reason:='BATCH_NOT_PUBLISHED';
  elsif not public.geolock_lock_listing_donations(p_listing,
    array[case when v_l.source_type='DIRECT_DONATION' then 'AVAILABLE' else 'BATCHED' end])
    then v_reason:='DONATION_SET_NOT_READY';
  -- Early feasibility only (not a route guarantee): a permitted pickup must fit before
  -- the lease this claim would receive expires. Checked after every lock is held and
  -- before any claim, lease, task or donation write.
  elsif not coalesce((routing_private.claim_pickup_window(p_listing,clock_timestamp())->>'feasible')::boolean,false)
    then v_reason:='PICKUP_WINDOW_UNAVAILABLE';
  else
    select claim_lease_minutes into v_mins from public.coordination_config where singleton;
    if v_mins is null then raise exception 'CLAIM_LEASE_NOT_CONFIGURED'; end if;
    insert into public.donation_claims(listing_id,ngo_user_id,request_id)
      values(p_listing,v_actor,p_request) returning claim_id into v_claim;
    insert into public.claim_leases(claim_id,expires_at)
      values(v_claim,clock_timestamp()+make_interval(mins=>v_mins)) returning lease_id into v_lease;
    update public.listings set listing_status='CLAIMED',listing_version=listing_version+1
      where listing_id=p_listing;
    insert into public.pickup_tasks(claim_id,listing_id,ngo_user_id,pickup_road_node_id,load_kg)
      values(v_claim,p_listing,v_actor,v_l.pickup_road_node_id,v_l.listing_weight_kg);
    perform public.geolock_transition_listing_donations(p_listing,
      case when v_l.source_type='DIRECT_DONATION' then 'AVAILABLE' else 'BATCHED' end,'CLAIMED',v_claim,p_request,'CLAIM_ACCEPTED');
    v_success:=true;
  end if;
  v_outcome:=case when v_success then 'SUCCESS'
    when v_reason in ('OUTSIDE_GEOFENCE','ROUTE_UNAVAILABLE','PICKUP_WINDOW_UNAVAILABLE') then 'INELIGIBLE' else 'CONFLICT' end;
  update public.claim_requests set outcome=v_outcome,result_claim_id=v_claim,
    reason_code=v_reason,completed_at=clock_timestamp() where request_id=p_request;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
    request_id,claim_id,lease_id,previous_state,requested_state,resulting_state,
    reason_code,outcome,details,configuration_version,correlation_id,software_version)
  values(v_actor,'NGO','LISTING',p_listing,'CLAIM_ATTEMPT',p_request,v_claim,v_lease,
    v_l.listing_status,'CLAIMED',case when v_success then 'CLAIMED' else v_l.listing_status end,
    coalesce(v_reason,'CLAIM_ACCEPTED'),case when v_success then 'SUCCESS' else 'REJECTED' end,
    jsonb_build_object('ngo_id',v_actor,'listing_id',p_listing,'donation_id',v_l.donation_id,
      'batch_id',v_l.batch_id,'donation_ids',case when v_l.source_type='DIRECT_DONATION'
        then jsonb_build_array(v_l.donation_id) else coalesce((select jsonb_agg(m.donation_id order by m.donation_id)
          from public.hub_batch_members m where m.batch_id=v_l.batch_id and m.membership_status='ACTIVE'),'[]'::jsonb) end,
      'transaction_id',v_transaction),v_configuration,p_request,v_software);
  return jsonb_build_object('outcome',v_outcome,'claim_id',v_claim,
    'reason_code',v_reason,'replayed',false);
  exception when others then
    -- PostgreSQL has rolled back ONLY the claim subtransaction at this point.
    -- Cancellation/assertion failures are not caught by OTHERS and stay unconfirmed.
    get stacked diagnostics v_sqlstate=returned_sqlstate,v_error_message=message_text;
    v_failure_reason:=case when v_sqlstate='P0001'
      and v_error_message='IDEMPOTENCY_KEY_REUSED_WITH_DIFFERENT_PAYLOAD'
      then 'IDEMPOTENCY_KEY_REUSED_WITH_DIFFERENT_PAYLOAD'
      else 'CLAIM_TRANSACTION_ROLLED_BACK' end;
  end;
  -- No client report or inferred network outcome can reach this trusted path.
  -- Clear rolled-back generated IDs; rejected/failed attempts have no new lease.
  v_claim:=null; v_lease:=null;
  if v_l.listing_id is null then
    select * into v_l from public.listings where listing_id=p_listing;
  end if;
  if v_configuration is null then
    select config_version into v_configuration from public.coordination_config where singleton;
  end if;
  insert into public.operation_failure_events(request_id,actor_user_id,actor_role,
    operation_name,donation_id,listing_id,claim_id,reason_code,details)
  values(p_request,v_actor,'NGO','claim_listing',v_l.donation_id,p_listing,null,
    v_failure_reason,jsonb_build_object('sqlstate',v_sqlstate,
      'ngo_id',v_actor,'donation_id',v_l.donation_id,'batch_id',v_l.batch_id,
      'donation_ids',case when v_l.source_type='DIRECT_DONATION' then jsonb_build_array(v_l.donation_id)
        else coalesce((select jsonb_agg(m.donation_id order by m.donation_id) from public.hub_batch_members m
          where m.batch_id=v_l.batch_id and m.membership_status='ACTIVE'),'[]'::jsonb) end,
      'previous_state',v_l.listing_status,'requested_state','CLAIMED',
      'resulting_state',(select listing_status from public.listings where listing_id=p_listing),
      'lease_id',null,'outcome','ERROR','rollback_confirmed',true,
      'correlation_id',p_request,'transaction_id',v_transaction,
      'software_version',v_software,'configuration_version',v_configuration))
  on conflict(actor_user_id,request_id,listing_id,operation_name,reason_code)
    where operation_name='claim_listing' and actor_user_id is not null
      and request_id is not null and listing_id is not null
  do nothing returning failure_id into v_failure;
  if v_failure is null then
    select failure_id into strict v_failure from public.operation_failure_events
    where actor_user_id=v_actor and request_id=p_request and listing_id=p_listing
      and operation_name='claim_listing' and reason_code=v_failure_reason;
  end if;
  -- If audit persistence fails this outer transaction aborts; no confirmed failure is returned.
  return jsonb_build_object('outcome','ERROR','claim_id',null,
    'reason_code',v_failure_reason,'replayed',false,
    'rollback_confirmed',true,'failure_audit_id',v_failure);
end;
$$;


--
-- Name: close_my_collected_route(uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.close_my_collected_route(p_route uuid, p_depot_return_confirmed boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE b routing_private.bindings%rowtype; BEGIN
 b:=routing_private.lock_route(p_route,false);
 IF p_depot_return_confirmed IS DISTINCT FROM true THEN RAISE EXCEPTION 'DEPOT_RETURN_CONFIRMATION_REQUIRED'; END IF;
 IF b.closed_at IS NOT NULL THEN
  IF (SELECT route_status FROM public.pickup_routes WHERE route_id=p_route)<>'COMPLETED' THEN RAISE EXCEPTION 'ROUTE_NOT_COMPLETED'; END IF;
  RETURN;
 END IF;
 IF routing_private.coord_route_kind(p_route) IS DISTINCT FROM 'COLLECTED' OR NOT routing_private.has_recorded_pickup(p_route) THEN RAISE EXCEPTION 'ROUTE_FINAL_OUTCOME_NOT_AUTHORIZED'; END IF; PERFORM routing_private.close_collected(p_route);
END $$;


--
-- Name: close_my_resolved_route(uuid, boolean, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.close_my_resolved_route(p_route uuid, p_depot_return_confirmed boolean, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE ngo uuid:=auth.uid(); b routing_private.bindings%rowtype; payload jsonb; digest text; prior routing_private.mixed_route_closures%rowtype; result jsonb; n integer;
BEGIN
 IF ngo IS NULL OR p_request IS NULL THEN RAISE EXCEPTION 'AUTHENTICATION_AND_REQUEST_REQUIRED'; END IF;
 payload:=jsonb_build_object('route_id',p_route,'depot_return_confirmed',p_depot_return_confirmed); digest:=routing_private.hash(payload);
 PERFORM pg_advisory_xact_lock(hashtextextended('mixed-route-close:'||ngo::text||':'||p_request::text,0));
 SELECT * INTO prior FROM routing_private.mixed_route_closures WHERE ngo_id=ngo AND request_id=p_request;
 IF FOUND THEN IF prior.route_id<>p_route OR prior.payload_digest<>digest THEN RAISE EXCEPTION 'REQUEST_PAYLOAD_CONFLICT'; END IF; RETURN prior.result; END IF;
 b:=routing_private.lock_route(p_route,false);
 IF b.ngo_id IS DISTINCT FROM ngo OR b.closed_at IS NOT NULL OR (SELECT route_status FROM public.pickup_routes WHERE route_id=p_route) NOT IN('AUTHORISED','IN_PROGRESS') THEN RAISE EXCEPTION 'OWNED_ACTIVE_ROUTE_REQUIRED'; END IF;
 IF NOT routing_private.has_recorded_pickup(p_route) OR routing_private.coord_route_kind(p_route) NOT IN('NO_COLLECTION','MIXED_OUTCOME') OR routing_private.coord_route_kind(p_route) IS NULL THEN RAISE EXCEPTION 'ROUTE_FINAL_OUTCOME_NOT_AUTHORIZED'; END IF; IF p_depot_return_confirmed IS DISTINCT FROM true THEN RAISE EXCEPTION 'DEPOT_RETURN_CONFIRMATION_REQUIRED'; END IF;
 IF EXISTS(SELECT 1 FROM resolution_private.cases c WHERE c.route_id=p_route AND c.status IN('AWAITING_EVIDENCE','MANUAL_REVIEW')) THEN RAISE EXCEPTION 'WHOLE_ROUTE_INTERRUPTION_REQUIRES_RECONCILIATION'; END IF;
 IF NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=p_route AND d.status='RESOLVED_UNCOLLECTED') THEN RAISE EXCEPTION 'MIXED_OUTCOME_REQUIRED'; END IF;
 IF EXISTS(SELECT 1 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) JOIN public.donation_claims c USING(claim_id) JOIN public.claim_leases le USING(claim_id)
   LEFT JOIN routing_private.deferred_stops d ON d.route_id=i.route_id AND d.task_id=i.task_id
   WHERE i.route_id=p_route AND NOT routing_private.is_detached(p_route,i.task_id) AND NOT ((i.collected_at IS NOT NULL AND t.task_status='COLLECTED' AND c.claim_status='COMPLETED' AND le.lease_status='COMPLETED')
    OR (d.status='RESOLVED_UNCOLLECTED' AND i.released_at IS NOT NULL AND t.task_status='STALE' AND c.claim_status='RELEASED' AND le.lease_status='RELEASED')))
  THEN RAISE EXCEPTION 'ROUTE_HAS_UNRESOLVED_TASKS'; END IF;
 IF EXISTS(SELECT 1 FROM public.active_task_route_assignments a JOIN public.pickup_tasks t USING(task_id) JOIN routing_private.items i USING(route_id,task_id) WHERE a.route_id=p_route AND NOT(t.task_status='COLLECTED' AND i.collected_at IS NOT NULL)) THEN RAISE EXCEPTION 'ROUTE_ASSIGNMENT_REMAINS'; END IF;
 SELECT count(*) INTO n FROM routing_private.items WHERE route_id=p_route AND NOT routing_private.is_detached(p_route,task_id);
 result:=jsonb_build_object('route_id',p_route,'route_status','ABANDONED','outcome',routing_private.coord_route_kind(p_route),'final_pickup_count',n,'collected_pickup_count',(SELECT count(*) FROM routing_private.items WHERE route_id=p_route AND collected_at IS NOT NULL),'request_id',p_request);
 INSERT INTO routing_private.mixed_route_closures(route_id,ngo_id,request_id,payload_digest,transaction_id,result,accountability_confirmed)
 VALUES(p_route,ngo,p_request,digest,pg_current_xact_id(),result,true);
 DELETE FROM public.active_task_route_assignments WHERE route_id=p_route;
 UPDATE routing_private.items SET release_xid=pg_current_xact_id(),released_at=coalesce(released_at,clock_timestamp()) WHERE route_id=p_route;
 UPDATE public.pickup_routes SET route_status='ABANDONED' WHERE route_id=p_route;
 UPDATE routing_private.bindings SET closed_at=clock_timestamp() WHERE route_id=p_route;
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,request_id,outcome,details)
 VALUES(ngo,'NGO','ROUTE',p_route,'CLOSE_MIXED_OUTCOME_ROUTE',p_request,'SUCCESS',jsonb_build_object('final_pickup_count',n,'collected_pickup_count',(SELECT count(*) FROM routing_private.items WHERE route_id=p_route AND collected_at IS NOT NULL),'resolved_uncollected_count',(SELECT count(*) FROM routing_private.deferred_stops WHERE route_id=p_route AND status='RESOLVED_UNCOLLECTED'),'vehicle_depot_return_confirmed',true,'closure_kind',result->>'outcome','vehicle_accountability_confirmed',true,'meaning','At least one independently resolved uncollected pickup; every pickup has a valid final outcome.'));
 RETURN result;
END $$;


--
-- Name: complete_pickup(uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.complete_pickup(p_claim uuid, p_handover_confirmed boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE tid uuid; rid uuid; b routing_private.bindings%rowtype; BEGIN
 SELECT t.task_id,i.route_id INTO tid,rid FROM public.pickup_tasks t LEFT JOIN routing_private.items i ON i.task_id=t.task_id AND i.released_at IS NULL WHERE t.claim_id=p_claim;
 IF rid IS NULL THEN
  PERFORM routing_private.actor_lock(auth.uid(),false);
  UPDATE routing_private.legacy_inflight SET complete_xid=pg_current_xact_id() WHERE task_id=tid;
  IF NOT FOUND THEN RAISE EXCEPTION 'NO_AUTHORIZED_OR_LEGACY_INFLIGHT_TASK'; END IF;
  PERFORM routing_private.legacy_complete_pickup(p_claim,p_handover_confirmed); RETURN;
 END IF;
 b:=routing_private.lock_route(rid,false);
 UPDATE routing_private.items SET complete_xid=pg_current_xact_id() WHERE route_id=rid AND task_id=tid AND consumed_at IS NOT NULL AND collected_at IS NULL;
 IF NOT FOUND THEN RAISE EXCEPTION 'PICKUP_NOT_STARTED'; END IF;
 PERFORM routing_private.legacy_complete_pickup(p_claim,p_handover_confirmed);
 UPDATE routing_private.items SET collected_at=clock_timestamp() WHERE route_id=rid AND task_id=tid;
 -- Collection is not depot return. Keep reservations until protected closure.
END $$;


--
-- Name: confirm_hub_receipt(uuid, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.confirm_hub_receipt(p_reservation uuid, p_received_weight numeric) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_actor uuid:=auth.uid(); v_r public.hub_reservations%rowtype;
  v_d public.donations%rowtype; v_h public.community_hubs%rowtype; v_receipt uuid;
  v_donation_id uuid; v_hub_id uuid;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  select donation_id,hub_id into v_donation_id,v_hub_id
  from public.hub_reservations where reservation_id=p_reservation;
  if not found then raise exception 'RESERVATION_NOT_FOUND'; end if;
  select * into v_d from public.donations where donation_id=v_donation_id for update;
  if not found then raise exception 'DONATION_NOT_FOUND'; end if;
  perform 1 from public.community_hubs where hub_id=v_hub_id for update;
  select * into v_h from public.community_hubs where hub_id=v_hub_id;
  if v_h.admin_user_id is distinct from v_actor then raise exception 'NOT_HUB_ADMIN'; end if;
  select * into v_r from public.hub_reservations
  where reservation_id=p_reservation for update;
  if v_r.donation_id is distinct from v_donation_id or v_r.hub_id is distinct from v_hub_id
     or v_r.reservation_status<>'ACTIVE' or v_r.expires_at<=clock_timestamp() then
    raise exception 'RESERVATION_NOT_ACTIVE';
  end if;
  if v_d.donation_status<>'HUB_ASSIGNED' then raise exception 'INVALID_DONATION_STATE'; end if;
  if p_received_weight<=0 or p_received_weight>v_r.reserved_weight_kg then
    raise exception 'RECEIVED_WEIGHT_EXCEEDS_RESERVATION';
  end if;
  insert into public.hub_receipts(reservation_id,donation_id,hub_id,received_by,received_weight_kg)
  values(v_r.reservation_id,v_r.donation_id,v_r.hub_id,v_actor,p_received_weight)
  returning receipt_id into v_receipt;
  insert into public.hub_inventory(donation_id,hub_id)
  values(v_r.donation_id,v_r.hub_id);
  update public.hub_reservations set reservation_status='CONSUMED'
  where reservation_id=p_reservation and reservation_status='ACTIVE';
  update public.donations set donation_status='AT_HUB'
  where donation_id=v_donation_id;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,
    event_type,previous_state,requested_state,resulting_state,outcome,details,
    correlation_id,configuration_version)
  select v_actor,'HUB_ADMIN','DONATION',v_donation_id,'CONFIRM_HUB_RECEIPT',
    'HUB_ASSIGNED','AT_HUB','AT_HUB','SUCCESS',
    jsonb_build_object('receipt_id',v_receipt,'reservation_id',p_reservation,
      'hub_id',v_hub_id),v_receipt,c.config_version
  from public.coordination_config c where c.singleton;
  return v_receipt;
end;
$$;


--
-- Name: confirm_my_route_depot_checkpoint(uuid, boolean, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.confirm_my_route_depot_checkpoint(p_route uuid, p_confirmed boolean, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE b routing_private.bindings%rowtype; actor text:='user:'||auth.uid(); payload jsonb:=jsonb_build_object('route',p_route,'confirmed',p_confirmed); prior jsonb; result jsonb;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM routing_private.bindings WHERE route_id=p_route AND ngo_id=auth.uid()) THEN RAISE EXCEPTION 'NOT_ROUTE_OWNER'; END IF;
 prior:=resolution_private.receipt(actor,p_request,'VEHICLE_CHECKPOINT',payload); IF prior IS NOT NULL THEN RETURN prior; END IF;
 b:=routing_private.lock_route(p_route,false);
 IF p_confirmed IS DISTINCT FROM true OR NOT routing_private.coord_checkpoint_required(p_route) OR b.closed_at IS NOT NULL OR b.started_at IS NULL OR EXISTS(SELECT 1 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) WHERE i.route_id=p_route AND t.task_status='DISPATCHED') THEN RAISE EXCEPTION 'VEHICLE_CHECKPOINT_NOT_AUTHORIZED'; END IF;
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,request_id,outcome,details)
 SELECT auth.uid(),'NGO','ROUTE',p_route,'VEHICLE_AT_DEPOT_CHECKPOINT',p_request,'SUCCESS',jsonb_build_object('depot',v.depot_road_node_id,'vehicle_version',v.vehicle_version,'vehicle_accountability_confirmed',true) FROM public.vehicles v WHERE v.vehicle_id=b.vehicle_id AND v.depot_road_node_id=fleet_private.require_depot(b.ngo_id);
 IF NOT FOUND THEN RAISE EXCEPTION 'VEHICLE_DEPOT_STALE'; END IF;
 result:=jsonb_build_object('outcome','SUCCESS','route_id',p_route,'checkpoint_confirmed',true);
 RETURN resolution_private.save_receipt(actor,p_request,'VEHICLE_CHECKPOINT',payload,result);
END $$;


--
-- Name: create_and_validate_donation(text, text, text, double precision, double precision, jsonb, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_and_validate_donation(p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare
  v_actor uuid:=auth.uid(); v_donation uuid; v_item jsonb;
  v_count integer:=0; v_weight numeric(12,3):=0; v_threshold numeric(12,3);
  v_path text; v_category uuid; v_qty integer; v_unit numeric(12,3);
  v_status text; v_config_version text; v_raw_unit numeric;
begin
  if v_actor is null or not exists(
    select 1 from public.donor_profiles where user_id=v_actor
  ) then raise exception 'DONOR_ONLY'; end if;
  if nullif(btrim(p_title),'') is null or nullif(btrim(p_pickup_address),'') is null
     or p_latitude is null or p_longitude is null
     or p_latitude not between -90 and 90 or p_longitude not between -180 and 180 then
    raise exception 'INVALID_DONATION_LOCATION_OR_TITLE';
  end if;
  if nullif(btrim(coalesce(p_description,'')),'') is null then
    raise exception 'DONATION_DESCRIPTION_REQUIRED';
  end if;
  if char_length(p_description)>1000 then
    raise exception 'DONATION_DESCRIPTION_TOO_LONG';
  end if;
  if jsonb_typeof(p_items) is distinct from 'array' then
    raise exception 'AT_LEAST_ONE_ITEM_REQUIRED';
  end if;
  if jsonb_array_length(p_items)=0 then raise exception 'AT_LEAST_ONE_ITEM_REQUIRED'; end if;
  select donation_direct_min_kg, config_version into v_threshold, v_config_version
  from public.coordination_config where singleton;
  if v_threshold is null then raise exception 'DONATION_THRESHOLD_NOT_CONFIGURED'; end if;

  -- The parent must temporarily be SUBMITTED so V3's item guard permits these
  -- inserts. This row is not externally visible until the whole RPC commits.
  insert into public.donations(
    donor_user_id,title,description,pickup_address,latitude,longitude,
    pickup_road_node_id,donation_status
  ) values(
    v_actor,p_title,p_description,p_pickup_address,p_latitude,p_longitude,
    p_pickup_road_node_id,'SUBMITTED'
  ) returning donation_id into v_donation;

  for v_item in select value from jsonb_array_elements(p_items) loop
    v_category:=(v_item->>'category_id')::uuid;
    v_qty:=(v_item->>'quantity')::integer;
    v_raw_unit:=(v_item->>'unit_weight_kg')::numeric;
    if v_raw_unit in ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric) then
      raise exception 'INVALID_DONATION_ITEM';
    end if;
    v_unit:=v_raw_unit;
    if v_qty is null or v_qty<=0 or v_unit is null or v_unit<=0
       or nullif(btrim(v_item->>'item_name'),'') is null
       or not exists(select 1 from public.donation_categories
         where category_id=v_category and active_flag) then
      raise exception 'INVALID_DONATION_ITEM';
    end if;
    insert into public.donation_items(
      donation_id,category_id,item_name,description,quantity,unit_label,
      unit_weight_kg,item_condition
    ) values(
      v_donation,v_category,v_item->>'item_name',v_item->>'description',
      v_qty,coalesce(v_item->>'unit_label','piece'),v_unit,
      coalesce(v_item->>'item_condition','GOOD')
    );
    v_count:=v_count+1;
    v_weight:=v_weight+(v_qty*v_unit);
  end loop;
  if v_count=0 or v_weight<=0 then raise exception 'INVALID_TOTAL_WEIGHT'; end if;

  v_path:=case when v_weight>=v_threshold then 'DIRECT_PICKUP' else 'HUB_COLLECTION' end;
  v_status:=case when v_path='DIRECT_PICKUP' then 'AVAILABLE' else 'SUBMITTED' end;
  update public.donations set donation_status=v_status,
    collection_path=v_path,total_weight_kg=v_weight
  where donation_id=v_donation;

  if v_path='DIRECT_PICKUP' then
    insert into public.listings(
      source_type,donation_id,listing_weight_kg,pickup_latitude,
      pickup_longitude,pickup_road_node_id,listing_expires_at
    ) values(
      'DIRECT_DONATION',v_donation,v_weight,p_latitude,p_longitude,
      p_pickup_road_node_id,null
    );
  end if;

  insert into public.audit_events(
    actor_user_id,actor_role,entity_type,entity_id,event_type,
    previous_state,requested_state,resulting_state,outcome,details,configuration_version
  )
  values (v_actor,'DONOR','DONATION',v_donation,'CREATE_DONATION',
    null,v_status,v_status,'SUCCESS',
    jsonb_build_object('validation_passed',true,'weight_kg',v_weight,
      'collection_path',v_path,'threshold_kg',v_threshold),v_config_version);
  return v_donation;
end;
$$;


--
-- Name: create_donation_with_images(uuid, text, text, text, double precision, double precision, jsonb, text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_donation_with_images(p_request uuid, p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text, p_images jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'storage', 'pg_temp'
    AS $_$
declare
  v_actor uuid:=auth.uid();
  v_digest text;
  v_existing public.donation_create_requests%rowtype;
  v_donation uuid;
  v_image jsonb;
  v_order integer:=0;
  v_path text;
  v_type text;
  v_size integer;
  v_ext text;
  v_stored_size bigint;
  v_stored_type text;
  v_role text;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  if p_request is null then raise exception 'REQUEST_ID_REQUIRED'; end if;
  if nullif(btrim(p_title),'') is null or char_length(btrim(p_title))>80 then
    raise exception 'INVALID_DONATION_TITLE';
  end if;
  if p_description is not null and char_length(p_description)>1000 then
    raise exception 'DONATION_DESCRIPTION_TOO_LONG';
  end if;
  if jsonb_typeof(p_images) is distinct from 'array'
     or jsonb_array_length(p_images) not between 1 and 3 then
    raise exception 'ONE_TO_THREE_PHOTOS_REQUIRED';
  end if;
  v_digest:=md5(jsonb_build_object(
    'title',btrim(p_title),'description',p_description,'address',p_pickup_address,
    'lat',p_latitude,'lon',p_longitude,'items',p_items,'road_node',p_pickup_road_node_id,
    'images',p_images
  )::text);
  insert into public.donation_create_requests(request_id,donor_user_id,request_digest)
  values(p_request,v_actor,v_digest) on conflict(request_id) do nothing;
  select * into v_existing from public.donation_create_requests
  where request_id=p_request for update;
  if v_existing.donor_user_id<>v_actor or v_existing.request_digest<>v_digest then
    raise exception 'IDEMPOTENCY_KEY_REUSED_WITH_DIFFERENT_PAYLOAD';
  end if;
  if v_existing.donation_id is not null then return v_existing.donation_id; end if;

  for v_image in select value from jsonb_array_elements(p_images) loop
    v_order:=v_order+1;
    v_path:=v_image->>'storage_path';
    v_type:=v_image->>'content_type';
    v_size:=nullif(v_image->>'size_bytes','')::integer;
    v_ext:=lower(split_part(v_path,'.',array_length(string_to_array(v_path,'.'),1)));
    if v_path !~ ('^'||v_actor::text||'/pending/'||p_request::text||'/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.](jpg|jpeg|png|webp)$')
       or v_size is null or v_size not between 1 and 5242880
       or v_type not in ('image/jpeg','image/png','image/webp')
       or (v_ext in ('jpg','jpeg') and v_type<>'image/jpeg')
       or (v_ext='png' and v_type<>'image/png')
       or (v_ext='webp' and v_type<>'image/webp') then
      raise exception 'INVALID_DONATION_IMAGE_%',v_order;
    end if;
    select nullif(o.metadata->>'size','')::bigint,o.metadata->>'mimetype'
      into v_stored_size,v_stored_type
    from storage.objects o
    where o.bucket_id='geolock-donation-images' and o.name=v_path;
    if not found or v_stored_size is null or v_stored_size<>v_size
       or v_stored_type<>v_type then
      raise exception 'STAGED_DONATION_IMAGE_MISSING_OR_MISMATCHED_%',v_order;
    end if;
  end loop;

  v_donation:=public.create_and_validate_donation(
    p_title,p_description,p_pickup_address,p_latitude,p_longitude,
    p_items,p_pickup_road_node_id
  );
  v_order:=0;
  for v_image in select value from jsonb_array_elements(p_images) loop
    v_order:=v_order+1;
    insert into public.donation_images(
      donation_id,owner_user_id,storage_path,content_type,size_bytes,is_primary,display_order
    ) values(
      v_donation,v_actor,v_image->>'storage_path',v_image->>'content_type',
      (v_image->>'size_bytes')::integer,v_order=1,v_order::smallint
    );
  end loop;
  update public.donation_create_requests set donation_id=v_donation
  where request_id=p_request;
  select role into v_role from public.user_profiles where user_id=v_actor;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
    requested_state,resulting_state,outcome,details,configuration_version)
  values(v_actor,v_role,'DONATION',v_donation,'DONATION_PHOTOS_ATTACHED',
    'ONE_TO_THREE_PHOTOS','ONE_TO_THREE_PHOTOS','SUCCESS',
    jsonb_build_object('request_id',p_request,'photo_count',v_order),
    (select config_version from public.coordination_config where singleton));
  return v_donation;
end;
$_$;


--
-- Name: create_donation_with_item_photos(uuid, text, text, text, double precision, double precision, jsonb, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_donation_with_item_photos(p_request uuid, p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'storage', 'pg_temp'
    AS $_$
declare
  v_actor uuid := auth.uid();
  v_digest text;
  v_existing public.donation_create_requests%rowtype;
  v_donation uuid;
  v_item jsonb;
  v_photo jsonb;
  v_n integer;
  v_pos integer;
  v_photos integer := 0;
  v_order integer := 0;
  v_canonical jsonb;
  v_items_for_validation jsonb;
  v_paths text[] := '{}';
  v_path text;
  v_type text;
  v_size integer;
  v_ext text;
  v_stored_size bigint;
  v_stored_type text;
  v_item_id uuid;
  v_role text;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  if p_request is null then raise exception 'REQUEST_ID_REQUIRED'; end if;
  if nullif(btrim(p_title),'') is null or char_length(btrim(p_title))>80 then
    raise exception 'INVALID_DONATION_TITLE';
  end if;
  if p_description is not null and char_length(p_description)>1000 then
    raise exception 'DONATION_DESCRIPTION_TOO_LONG';
  end if;
  if jsonb_typeof(p_items) is distinct from 'array'
     or jsonb_array_length(p_items) not between 1 and 30 then
    raise exception 'ONE_TO_THIRTY_ITEMS_REQUIRED';
  end if;
  v_n := jsonb_array_length(p_items);

  -- Explicit positions 1..n (never inferred from array order) and at most one photo object per item.
  for v_item in select e.value from jsonb_array_elements(p_items) e loop
    if jsonb_typeof(v_item) is distinct from 'object' then raise exception 'INVALID_DONATION_ITEM'; end if;
    if jsonb_typeof(v_item->'item_position') is distinct from 'number'
       or (v_item->>'item_position') !~ '^[1-9][0-9]?$' then
      raise exception 'INVALID_ITEM_POSITIONS';
    end if;
    v_photo := v_item->'photo';
    if v_photo is not null and jsonb_typeof(v_photo) <> 'null' then
      if jsonb_typeof(v_photo) <> 'object' then raise exception 'ONE_PHOTO_PER_ITEM'; end if;
      v_photos := v_photos + 1;
    end if;
  end loop;
  if (select count(distinct (e->>'item_position')::integer) from jsonb_array_elements(p_items) e) <> v_n
     or exists(select 1 from jsonb_array_elements(p_items) e
               where (e->>'item_position')::integer not between 1 and v_n) then
    raise exception 'INVALID_ITEM_POSITIONS';
  end if;
  if v_photos = 0 then raise exception 'AT_LEAST_ONE_ITEM_PHOTO_REQUIRED'; end if;

  -- Same idempotency contract as create_donation_with_images. The mode tag keeps a
  -- request ID from ever matching a legacy-RPC payload.
  select jsonb_agg(e order by (e->>'item_position')::integer) into v_canonical
    from jsonb_array_elements(p_items) e;
  v_digest := md5(jsonb_build_object(
    'mode','ITEM_PHOTOS_V1','title',btrim(p_title),'description',p_description,
    'address',p_pickup_address,'lat',p_latitude,'lon',p_longitude,
    'items',v_canonical,'road_node',p_pickup_road_node_id)::text);
  insert into public.donation_create_requests(request_id,donor_user_id,request_digest)
  values(p_request,v_actor,v_digest) on conflict(request_id) do nothing;
  select * into v_existing from public.donation_create_requests
  where request_id=p_request for update;
  if v_existing.donor_user_id<>v_actor or v_existing.request_digest<>v_digest then
    raise exception 'IDEMPOTENCY_KEY_REUSED_WITH_DIFFERENT_PAYLOAD';
  end if;
  if v_existing.donation_id is not null then return v_existing.donation_id; end if;

  -- Every item needs exactly one photo (20261128120000). Checked after the replay above, so a
  -- retry of a donation committed under the earlier rule still returns that donation. The
  -- exception rolls back the request row inserted above together with everything else.
  if v_photos <> v_n then
    select min((e->>'item_position')::integer) into v_pos from jsonb_array_elements(p_items) e
     where e->'photo' is null or jsonb_typeof(e->'photo') = 'null';
    raise exception 'ITEM_PHOTO_REQUIRED_%', v_pos;
  end if;

  -- Same staged-upload checks as create_donation_with_images, per item.
  for v_item in select e from jsonb_array_elements(v_canonical) e loop
    v_pos := (v_item->>'item_position')::integer;
    v_photo := v_item->'photo';
    continue when v_photo is null or jsonb_typeof(v_photo) = 'null';
    if exists(select 1 from jsonb_object_keys(v_photo) k
              where k not in ('storage_path','content_type','size_bytes')) then
      raise exception 'INVALID_ITEM_PHOTO_%', v_pos;
    end if;
    v_path := v_photo->>'storage_path';
    v_type := v_photo->>'content_type';
    v_size := case when jsonb_typeof(v_photo->'size_bytes') = 'number'
                     and (v_photo->>'size_bytes') ~ '^[0-9]{1,9}$'
                   then (v_photo->>'size_bytes')::integer end;
    v_ext := lower(split_part(v_path,'.',array_length(string_to_array(v_path,'.'),1)));
    if v_path is null
       or v_path !~ ('^'||v_actor::text||'/pending/'||p_request::text||'/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.](jpg|jpeg|png|webp)$')
       or v_size is null or v_size not between 1 and 5242880
       or v_type is null or v_type not in ('image/jpeg','image/png','image/webp')
       or (v_ext in ('jpg','jpeg') and v_type<>'image/jpeg')
       or (v_ext='png' and v_type<>'image/png')
       or (v_ext='webp' and v_type<>'image/webp') then
      raise exception 'INVALID_ITEM_PHOTO_%', v_pos;
    end if;
    if v_path = any(v_paths) then raise exception 'DUPLICATE_ITEM_PHOTO_%', v_pos; end if;
    v_paths := v_paths || v_path;
    if exists(select 1 from public.donation_images i where i.storage_path = v_path)
       or exists(select 1 from public.hub_batch_images i where i.storage_path = v_path) then
      raise exception 'ITEM_PHOTO_ALREADY_ATTACHED_%', v_pos;
    end if;
    select nullif(o.metadata->>'size','')::bigint, o.metadata->>'mimetype'
      into v_stored_size, v_stored_type
    from storage.objects o
    where o.bucket_id='geolock-donation-images' and o.name=v_path;
    if not found or v_stored_size is null or v_stored_size<>v_size or v_stored_type<>v_type then
      raise exception 'STAGED_ITEM_PHOTO_MISSING_OR_MISMATCHED_%', v_pos;
    end if;
  end loop;

  -- Unchanged validation, weight and 10 kg classification, listing creation and
  -- CREATE_DONATION audit. Items are passed in explicit position order.
  select jsonb_agg((e - 'photo' - 'item_position') order by (e->>'item_position')::integer)
    into v_items_for_validation from jsonb_array_elements(p_items) e;
  v_donation := public.create_and_validate_donation(
    p_title,p_description,p_pickup_address,p_latitude,p_longitude,
    v_items_for_validation,p_pickup_road_node_id);

  -- Prove every stored position holds the item the client sent for that position.
  if (select count(*) from public.donation_items i where i.donation_id=v_donation) <> v_n
     or exists(
       select 1 from jsonb_array_elements(p_items) e
       left join public.donation_items i
         on i.donation_id=v_donation and i.item_position=(e->>'item_position')::integer
       where i.item_id is null
          or i.item_name is distinct from e->>'item_name'
          or i.category_id is distinct from (e->>'category_id')::uuid
          or i.quantity is distinct from (e->>'quantity')::integer
          or i.unit_weight_kg is distinct from (e->>'unit_weight_kg')::numeric(12,3)) then
    raise exception 'ITEM_POSITION_MISMATCH';
  end if;

  -- One image per photographed item; display_order follows item position.
  for v_item in select e from jsonb_array_elements(v_canonical) e
                where jsonb_typeof(e->'photo') = 'object' loop
    v_order := v_order + 1;
    select i.item_id into v_item_id from public.donation_items i
    where i.donation_id=v_donation and i.item_position=(v_item->>'item_position')::integer;
    insert into public.donation_images(
      donation_id,owner_user_id,storage_path,content_type,size_bytes,is_primary,display_order,item_id
    ) values(
      v_donation,v_actor,v_item->'photo'->>'storage_path',v_item->'photo'->>'content_type',
      (v_item->'photo'->>'size_bytes')::integer,v_order=1,v_order::smallint,v_item_id
    );
  end loop;

  update public.donation_create_requests set donation_id=v_donation
  where request_id=p_request;
  select role into v_role from public.user_profiles where user_id=v_actor;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
    requested_state,resulting_state,outcome,details,configuration_version)
  values(v_actor,v_role,'DONATION',v_donation,'DONATION_PHOTOS_ATTACHED',
    'ITEM_PHOTOS','ITEM_PHOTOS','SUCCESS',
    jsonb_build_object('request_id',p_request,'photo_count',v_order,'item_count',v_n,
      'photo_mode','ITEM_LEVEL'),
    (select config_version from public.coordination_config where singleton));
  return v_donation;
end;
$_$;


--
-- Name: deactivate_my_vehicle(uuid, bigint); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.deactivate_my_vehicle(p_vehicle_id uuid, p_expected_version bigint) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE v_actor uuid:=fleet_private.require_ngo(); v public.vehicles%rowtype;
BEGIN
  SELECT * INTO v FROM public.vehicles WHERE vehicle_id=p_vehicle_id AND ngo_user_id=v_actor FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'VEHICLE_NOT_FOUND'; END IF;
  IF p_expected_version IS NULL OR v.vehicle_version<>p_expected_version THEN RAISE EXCEPTION 'VEHICLE_VERSION_CONFLICT'; END IF;
  UPDATE public.vehicles SET active_flag=false,available_for_planning=false WHERE vehicle_id=v.vehicle_id RETURNING * INTO v;
  RETURN to_jsonb(v)-'registration_payload';
END $$;


--
-- Name: defer_my_pickup_for_reconciliation(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.defer_my_pickup_for_reconciliation(p_claim uuid, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE ngo uuid:=auth.uid(); b routing_private.bindings%rowtype; i routing_private.items%rowtype;
 t public.pickup_tasks%rowtype; c public.donation_claims%rowtype; le public.claim_leases%rowtype;
 payload jsonb; digest text; prior routing_private.deferred_requests%rowtype; result jsonb; why text;
BEGIN
 IF ngo IS NULL OR p_request IS NULL THEN RAISE EXCEPTION 'AUTHENTICATION_AND_REQUEST_REQUIRED'; END IF;
 payload:=jsonb_build_object('claim_id',p_claim); digest:=routing_private.hash(payload);
 PERFORM pg_advisory_xact_lock(hashtextextended('defer-pickup:'||ngo::text||':'||p_request::text,0));
 SELECT * INTO prior FROM routing_private.deferred_requests WHERE ngo_id=ngo AND request_id=p_request;
 IF FOUND THEN
  IF prior.payload_digest<>digest OR prior.route_id IS DISTINCT FROM (SELECT route_id FROM routing_private.items WHERE task_id=(SELECT task_id FROM public.pickup_tasks WHERE claim_id=p_claim)) THEN RAISE EXCEPTION 'REQUEST_PAYLOAD_CONFLICT'; END IF;
  RETURN prior.result;
 END IF;
 SELECT x.* INTO STRICT i FROM routing_private.items x JOIN public.pickup_tasks q USING(task_id) WHERE q.claim_id=p_claim AND x.released_at IS NULL;
 b:=routing_private.lock_route(i.route_id);
 SELECT * INTO STRICT t FROM public.pickup_tasks WHERE task_id=i.task_id;
 SELECT * INTO STRICT c FROM public.donation_claims WHERE claim_id=p_claim;
 SELECT * INTO STRICT le FROM public.claim_leases WHERE claim_id=p_claim;
 IF b.ngo_id IS DISTINCT FROM ngo OR t.ngo_user_id IS DISTINCT FROM ngo OR c.ngo_user_id IS DISTINCT FROM ngo
  OR b.closed_at IS NOT NULL
  OR (SELECT route_status FROM public.pickup_routes WHERE route_id=i.route_id) NOT IN('AUTHORISED','IN_PROGRESS')
  THEN RAISE EXCEPTION 'OWNED_STARTED_ROUTE_REQUIRED'; END IF;
 IF EXISTS(SELECT 1 FROM resolution_private.cases rc WHERE rc.route_id=i.route_id AND rc.status IN('AWAITING_EVIDENCE','MANUAL_REVIEW'))
  THEN RAISE EXCEPTION 'WHOLE_ROUTE_INTERRUPTION_REQUIRES_RECONCILIATION'; END IF;
 IF t.task_status NOT IN('PLANNED','CONFIRMED') OR i.consumed_at IS NOT NULL OR i.collected_at IS NOT NULL
  OR NOT EXISTS(SELECT 1 FROM public.active_task_route_assignments a WHERE a.route_id=i.route_id AND a.task_id=i.task_id)
  
  THEN RAISE EXCEPTION 'PICKUP_CUSTODY_REQUIRES_RECONCILIATION'; END IF;
 IF c.claim_status<>'RECONCILIATION_REQUIRED' OR le.lease_status<>'RECONCILIATION_REQUIRED'
  OR NOT EXISTS(SELECT 1 FROM public.claim_reconciliation_cases rc WHERE rc.claim_id=p_claim AND rc.case_status IN('OPEN','MANUAL_REVIEW'))
  THEN RAISE EXCEPTION 'CLAIM_RECONCILIATION_NOT_READY'; END IF;
 IF le.expires_at<=clock_timestamp() THEN why:='LEASE_EXPIRED'; ELSE why:='RECONCILIATION_REQUIRED'; END IF;
 INSERT INTO routing_private.deferred_stops(route_id,task_id,claim_id,ngo_id,request_id,reason)
 VALUES(i.route_id,i.task_id,p_claim,ngo,p_request,why);
 result:=jsonb_build_object('route_id',i.route_id,'task_id',i.task_id,'claim_id',p_claim,'status','DEFERRED','request_id',p_request);
 INSERT INTO routing_private.deferred_requests VALUES(ngo,p_request,i.route_id,i.task_id,digest,result,clock_timestamp());
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,request_id,claim_id,lease_id,outcome,details)
 VALUES(ngo,'NGO','ROUTE',i.route_id,'DEFER_PICKUP_RECONCILIATION',p_request,p_claim,le.lease_id,'SUCCESS',jsonb_build_object('task_id',i.task_id,'claim_id',p_claim,'reason',why,'released',false,'reassigned',false));
 RETURN result;
END $$;


--
-- Name: detach_my_unstarted_stop(uuid, uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.detach_my_unstarted_stop(p_route uuid, p_task uuid, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE ngo uuid:=fleet_private.require_ngo(); b routing_private.bindings%rowtype; s routing_private.snapshots%rowtype;
 prior routing_private.requests%rowtype; h text; i routing_private.items%rowtype; t public.pickup_tasks%rowtype;
 obs jsonb; proj jsonb; after jsonb; st jsonb; reason text; any_bad boolean; receipt jsonb; rstatus text; stop_row jsonb;
BEGIN
 IF p_route IS NULL OR p_task IS NULL OR p_request IS NULL THEN RAISE EXCEPTION 'ROUTE_TASK_AND_REQUEST_REQUIRED'; END IF;
 PERFORM routing_private.actor_lock(ngo);
 h:=routing_private.hash(jsonb_build_array('DETACH_STOP',p_route,p_task));
 SELECT * INTO prior FROM routing_private.requests WHERE ngo_id=ngo AND request_id=p_request;
 IF FOUND THEN
  IF prior.operation IS DISTINCT FROM 'DETACH_STOP' OR prior.payload_digest IS DISTINCT FROM h THEN RAISE EXCEPTION 'REQUEST_CONFLICT'; END IF;
  RETURN prior.result||jsonb_build_object('replayed',true);
 END IF;
 SELECT * INTO b FROM routing_private.bindings WHERE route_id=p_route;
 IF NOT FOUND OR b.ngo_id IS DISTINCT FROM ngo THEN RAISE EXCEPTION 'OWNED_MANAGED_ROUTE_NOT_FOUND'; END IF;
 b:=routing_private.lock_route(p_route,true);  -- canonical lock order
 SELECT sn.* INTO STRICT s FROM routing_private.candidates c JOIN routing_private.snapshots sn USING(snapshot_id) WHERE c.candidate_id=b.candidate_id;
 IF NOT routing_private.per_task_lease(s.body->'policy') THEN RAISE EXCEPTION 'DETACH_REQUIRES_PER_TASK_POLICY'; END IF;
 SELECT route_status INTO rstatus FROM public.pickup_routes WHERE route_id=p_route;
 IF b.closed_at IS NOT NULL OR rstatus NOT IN('AUTHORISED','IN_PROGRESS') THEN RAISE EXCEPTION 'ROUTE_NOT_ACTIVE'; END IF;
 IF EXISTS(SELECT 1 FROM resolution_private.cases c WHERE c.route_id=p_route AND c.status IN('AWAITING_EVIDENCE','MANUAL_REVIEW')) THEN
  RAISE EXCEPTION 'WHOLE_ROUTE_INTERRUPTION_REQUIRES_RECONCILIATION'; END IF;
 SELECT * INTO i FROM routing_private.items WHERE route_id=p_route AND task_id=p_task FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'STOP_NOT_ON_ROUTE'; END IF;
 IF i.released_at IS NOT NULL THEN RAISE EXCEPTION 'STOP_ALREADY_RELEASED'; END IF;
 IF i.consumed_at IS NOT NULL OR i.collected_at IS NOT NULL OR i.dispatch_xid IS NOT NULL OR i.complete_xid IS NOT NULL THEN
  RAISE EXCEPTION 'STOP_ALREADY_STARTED'; END IF;
 SELECT * INTO STRICT t FROM public.pickup_tasks WHERE task_id=p_task;
 IF t.task_status IN('DISPATCHED','COLLECTED') THEN RAISE EXCEPTION 'STOP_ALREADY_STARTED'; END IF;
 IF t.task_status IS DISTINCT FROM 'PLANNED' THEN RAISE EXCEPTION 'STOP_CUSTODY_UNCERTAIN'; END IF;
 IF EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=p_route AND d.task_id=p_task) THEN
  RAISE EXCEPTION 'STOP_UNDER_RECONCILIATION'; END IF;
 obs:=routing_private.observe_task(p_task);
 -- Complete authoritative custody evidence: claim/lease ACTIVE and unexpired,
 -- listing and every donation still CLAIMED, no reconciliation case and no
 -- recorded pickup start/completion for this claim.
 IF obs->'claim'->>'claim_status' IS DISTINCT FROM 'ACTIVE' OR obs->'lease'->>'lease_status' IS DISTINCT FROM 'ACTIVE'
  OR obs->'listing'->>'listing_status' IS DISTINCT FROM 'CLAIMED'
  OR coalesce(jsonb_array_length(obs->'donations'),0)=0
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(obs->'donations') d WHERE d->>'donation_status' IS DISTINCT FROM 'CLAIMED')
  OR EXISTS(SELECT 1 FROM public.claim_reconciliation_cases rc WHERE rc.claim_id=t.claim_id AND rc.case_status IN('OPEN','MANUAL_REVIEW'))
  OR EXISTS(SELECT 1 FROM public.audit_events a WHERE a.claim_id=t.claim_id AND a.outcome='SUCCESS' AND a.event_type IN('START_PICKUP','COMPLETE_PICKUP'))
 THEN RAISE EXCEPTION 'STOP_CUSTODY_UNCERTAIN'; END IF;
 IF (obs->'lease'->>'expires_at')::timestamptz<=clock_timestamp() THEN RAISE EXCEPTION 'LEASE_EXPIRED_RECOVERY_REQUIRED'; END IF;
 proj:=routing_private.project_remaining(p_route,clock_timestamp());
 SELECT p INTO st FROM jsonb_array_elements(proj->'stops') p WHERE p->>'task_id'=p_task::text;
 any_bad:=EXISTS(SELECT 1 FROM jsonb_array_elements(proj->'stops') p WHERE p->>'reason' IS NOT NULL);
 reason:=CASE WHEN st->>'reason' IS NOT NULL THEN st->>'reason'
  WHEN NOT any_bad AND NOT (proj->>'return_feasible')::boolean THEN 'ROUTE_RETURN' END;
 IF st IS NULL OR reason IS NULL OR (proj->>'feasible')::boolean THEN RAISE EXCEPTION 'STOP_STILL_FEASIBLE'; END IF;
 DELETE FROM public.active_task_route_assignments WHERE task_id=p_task AND route_id=p_route;
 -- The public stop row is moved into the append-only detachment evidence so
 -- vehicle holds, claim cancellation and route closure no longer see it.
 SELECT to_jsonb(ps) INTO stop_row FROM public.pickup_route_stops ps WHERE ps.route_id=p_route AND ps.task_id=p_task;
 IF stop_row IS NULL THEN RAISE EXCEPTION 'ROUTE_BINDING_DRIFT'; END IF;
 DELETE FROM public.pickup_route_stops WHERE route_id=p_route AND task_id=p_task;
 UPDATE routing_private.items SET release_xid=pg_current_xact_id() WHERE route_id=p_route AND task_id=p_task;
 UPDATE public.pickup_tasks SET task_status='CONFIRMED' WHERE task_id=p_task;   -- task_guard: PLANNED->CONFIRMED with release_xid
 UPDATE routing_private.items SET released_at=clock_timestamp() WHERE route_id=p_route AND task_id=p_task;
 INSERT INTO routing_private.detached_stops(route_id,task_id,claim_id,ngo_id,request_id,reason,projection,original_stop)
 VALUES(p_route,p_task,t.claim_id,ngo,p_request,reason,st,stop_row);
 after:=routing_private.project_remaining(p_route,clock_timestamp());
 receipt:=jsonb_build_object('contract','geolock.routing-detach-stop.v1','ngo_id',ngo,'request_id',p_request,
  'route_id',p_route,'task_id',p_task,'claim_id',t.claim_id,'reason',reason,'claim_status','ACTIVE','task_status','CONFIRMED',
  'detached_projection',st,'remaining_feasible',(after->>'feasible')::boolean,
  'remaining_stop_count',jsonb_array_length(after->'stops'),'replayed',false);
 INSERT INTO routing_private.requests(ngo_id,request_id,operation,payload_digest,result) VALUES(ngo,p_request,'DETACH_STOP',h,receipt);
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,request_id,claim_id,reason_code,outcome,details)
 VALUES(ngo,'NGO','ROUTE',p_route,'DETACH_UNSTARTED_STOP',p_request,t.claim_id,reason,'SUCCESS',
  jsonb_build_object('task_id',p_task,'projection',st,'claim_kept_active',true,'remaining_feasible',(after->>'feasible')::boolean));
 RETURN receipt;
END $$;


--
-- Name: discover_eligible_listing_cards(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_eligible_listing_cards() RETURNS TABLE(listing_id uuid, source_type text, title text, listing_weight_kg numeric, listing_created_at timestamp with time zone, collection_path text, distance_m double precision, routing_status text, primary_image_path text, batch_id uuid, donation_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    AS $$
declare v_ngo public.ngo_profiles%rowtype;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select * into v_ngo from public.ngo_profiles
   where user_id=auth.uid() and active_flag;
  if not found or v_ngo.location_verified_at is null then return; end if;
  return query
  select l.listing_id,l.source_type,
    case when l.source_type='DIRECT_DONATION' then d.title else 'Community Hub Batch' end,
    l.listing_weight_kg,l.created_at,
    case when l.source_type='DIRECT_DONATION' then d.collection_path else 'HUB_COLLECTION' end,
    public.geolock_road_eligible_km(v_ngo.user_id,l.listing_id)*1000,
    'READY'::text,
    case
      when l.source_type='DIRECT_DONATION'
        and public.can_read_geolock_donation_image(di.storage_path) then di.storage_path
      when l.source_type='HUB_BATCH'
        and public.can_read_geolock_batch_image(bi.storage_path) then bi.storage_path
      when l.source_type='HUB_BATCH'
        and public.can_read_geolock_donation_image(member_img.storage_path) then member_img.storage_path
      else null
    end,
    l.batch_id,l.donation_id
  from public.listings l
  join public.coordination_config cfg on cfg.singleton
  left join public.donations d on d.donation_id=l.donation_id
  left join public.hub_batches b on b.batch_id=l.batch_id
  left join lateral(select i.storage_path from public.donation_images i
    where i.donation_id=d.donation_id and i.display_order=1 limit 1) di on true
  left join lateral(select i.storage_path from public.hub_batch_images i
    where i.batch_id=b.batch_id and i.is_primary limit 1) bi on true
  left join lateral(select i.storage_path from public.hub_batch_members m
    join public.donation_images i on i.donation_id=m.donation_id and i.display_order=1
    join public.donations md on md.donation_id=m.donation_id
    where m.batch_id=b.batch_id and m.membership_status='ACTIVE'
    order by md.created_at,md.donation_id limit 1) member_img on true
  where l.listing_status='AVAILABLE'
    and (l.listing_expires_at is null or l.listing_expires_at>clock_timestamp())
    and public.geolock_road_eligible_km(v_ngo.user_id,l.listing_id) is not null
    and ((l.source_type='DIRECT_DONATION' and d.donation_status='AVAILABLE')
      or (l.source_type='HUB_BATCH' and b.batch_status='PUBLISHED'))
  order by l.created_at desc;
end;
$$;


--
-- Name: discover_eligible_listing_cards_v2(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_eligible_listing_cards_v2() RETURNS TABLE(listing_id uuid, source_type text, title text, listing_weight_kg numeric, listing_created_at timestamp with time zone, collection_path text, distance_m double precision, routing_status text, primary_image_path text, batch_id uuid, donation_id uuid, listing_total_item_quantity bigint)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    AS $$
declare v_ngo public.ngo_profiles%rowtype;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select * into v_ngo from public.ngo_profiles
   where user_id=auth.uid() and active_flag;
  if not found or v_ngo.location_verified_at is null then return; end if;
  return query
  select l.listing_id,l.source_type,
    case when l.source_type='DIRECT_DONATION' then d.title else 'Community Hub Batch' end,
    l.listing_weight_kg,l.created_at,
    case when l.source_type='DIRECT_DONATION' then d.collection_path else 'HUB_COLLECTION' end,
    public.geolock_road_eligible_km(v_ngo.user_id,l.listing_id)*1000,
    'READY'::text,
    case
      when l.source_type='DIRECT_DONATION'
        and public.can_read_geolock_donation_image(di.storage_path) then di.storage_path
      when l.source_type='HUB_BATCH'
        and public.can_read_geolock_batch_image(bi.storage_path) then bi.storage_path
      when l.source_type='HUB_BATCH'
        and public.can_read_geolock_donation_image(member_img.storage_path) then member_img.storage_path
      else null
    end,
    l.batch_id,l.donation_id,
    case l.source_type
      when 'DIRECT_DONATION' then (
        select sum(i.quantity) from public.donation_items i
        where i.donation_id = l.donation_id
      )
      when 'HUB_BATCH' then (
        select case when count(member.total_quantity) = count(*)
                    then sum(member.total_quantity)::bigint end
        from public.hub_batch_members m
        cross join lateral (
          select sum(i.quantity) as total_quantity
          from public.donation_items i where i.donation_id = m.donation_id
        ) member
        where m.batch_id = l.batch_id and m.membership_status = 'ACTIVE'
      )
    end
  from public.listings l
  join public.coordination_config cfg on cfg.singleton
  left join public.donations d on d.donation_id=l.donation_id
  left join public.hub_batches b on b.batch_id=l.batch_id
  left join lateral(select i.storage_path from public.donation_images i
    where i.donation_id=d.donation_id and i.display_order=1 limit 1) di on true
  left join lateral(select i.storage_path from public.hub_batch_images i
    where i.batch_id=b.batch_id and i.is_primary limit 1) bi on true
  left join lateral(select i.storage_path from public.hub_batch_members m
    join public.donation_images i on i.donation_id=m.donation_id and i.display_order=1
    join public.donations md on md.donation_id=m.donation_id
    where m.batch_id=b.batch_id and m.membership_status='ACTIVE'
    order by md.created_at,md.donation_id limit 1) member_img on true
  where l.listing_status='AVAILABLE'
    and (l.listing_expires_at is null or l.listing_expires_at>clock_timestamp())
    and public.geolock_road_eligible_km(v_ngo.user_id,l.listing_id) is not null
    and ((l.source_type='DIRECT_DONATION' and d.donation_status='AVAILABLE')
      or (l.source_type='HUB_BATCH' and b.batch_status='PUBLISHED'))
  order by l.created_at desc;
end;
$$;


--
-- Name: discover_eligible_listings(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.discover_eligible_listings() RETURNS TABLE(listing_id uuid, source_type text, listing_weight_kg numeric, listing_created_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_actor uuid:=auth.uid();v_ngo public.ngo_profiles%rowtype;
begin
 select * into v_ngo from public.ngo_profiles where user_id=v_actor and active_flag;
 if not found or v_ngo.location_verified_at is null then return; end if;
 return query
 select l.listing_id,l.source_type,l.listing_weight_kg,l.created_at
 from public.listings l join public.coordination_config cfg on cfg.singleton
 where l.listing_status='AVAILABLE'
 and (l.listing_expires_at is null or l.listing_expires_at>clock_timestamp())
 and public.geolock_road_eligible_km(v_ngo.user_id,l.listing_id) is not null
 and ((l.source_type='DIRECT_DONATION' and exists(
   select 1 from public.donations d where d.donation_id=l.donation_id
   and d.donation_status='AVAILABLE'))
 or (l.source_type='HUB_BATCH' and exists(
   select 1 from public.hub_batches b where b.batch_id=l.batch_id
   and b.batch_status='PUBLISHED')))
 order by l.created_at desc;
end $$;


--
-- Name: enforce_donation_transition(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.enforce_donation_transition() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
begin
  if new.donation_status is distinct from old.donation_status and not (
    (old.donation_status='SUBMITTED' and new.donation_status='AVAILABLE'
      and new.collection_path='DIRECT_PICKUP' and new.total_weight_kg>=10)
    or (old.donation_status='SUBMITTED' and new.donation_status='HUB_ASSIGNED'
      and new.collection_path='HUB_COLLECTION' and new.total_weight_kg>0 and new.total_weight_kg<10)
    or (old.donation_status in ('SUBMITTED','AVAILABLE','HUB_ASSIGNED') and new.donation_status='CANCELLED')
    or (old.donation_status='AVAILABLE' and new.donation_status='CLAIMED' and new.collection_path='DIRECT_PICKUP')
    or (old.donation_status='HUB_ASSIGNED' and new.donation_status='AT_HUB')
    or (old.donation_status='AT_HUB' and new.donation_status='BATCHED')
    or (old.donation_status='BATCHED' and new.donation_status='CLAIMED' and new.collection_path='HUB_COLLECTION')
    or (old.donation_status='CLAIMED' and new.donation_status='PICKUP_IN_PROGRESS')
    or (old.donation_status='CLAIMED' and new.donation_status='AVAILABLE' and new.collection_path='DIRECT_PICKUP')
    or (old.donation_status='CLAIMED' and new.donation_status='BATCHED' and new.collection_path='HUB_COLLECTION')
    or (old.donation_status='PICKUP_IN_PROGRESS' and new.donation_status='COLLECTED')
    -- booking expired or released: no hub holds space, the donor chooses again
    or (old.donation_status='HUB_ASSIGNED' and new.donation_status='SUBMITTED'
      and new.collection_path='HUB_COLLECTION'
      and not exists(select 1 from public.hub_reservations r
        where r.donation_id=old.donation_id and r.reservation_status='ACTIVE')
      and not exists(select 1 from public.hub_receipts hr where hr.donation_id=old.donation_id))
    or (old.donation_status='PICKUP_IN_PROGRESS'
      and ((new.donation_status='AVAILABLE' and new.collection_path='DIRECT_PICKUP')
        or (new.donation_status='BATCHED' and new.collection_path='HUB_COLLECTION'))
      and (resolution_private.release_allowed(old.donation_id,new.donation_status) OR routing_private.coord_release_allowed(old.donation_id,new.donation_status)))
  ) then
    raise exception 'INVALID_DONATION_TRANSITION: % -> %',old.donation_status,new.donation_status;
  end if;
  new.updated_at=clock_timestamp();
  return new;
end;
$$;


--
-- Name: enforce_listing_transition(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.enforce_listing_transition() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
 if tg_op='UPDATE' and new.listing_status is distinct from old.listing_status then
   if not ((old.listing_status='AVAILABLE' and new.listing_status in ('CLAIMED','CANCELLED'))
       or (old.listing_status='CLAIMED' and new.listing_status in ('AVAILABLE','CLOSED')))
   then raise exception 'INVALID_LISTING_TRANSITION'; end if;
 end if;
 return new;
end $$;


--
-- Name: expire_hub_bookings(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.expire_hub_bookings(p_limit integer DEFAULT 200) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_n integer := 0; r record;
begin
  -- A booking that reached the hub's last closing time with no receipt has expired.
  -- Rows a donor or hub admin is changing right now are skipped and picked up next minute.
  for r in
    select res.reservation_id, res.donation_id, res.hub_id
    from public.hub_reservations res
    join public.donations d on d.donation_id = res.donation_id
    where res.reservation_status = 'ACTIVE'
      and res.expires_at <= clock_timestamp()
      and d.donation_status = 'HUB_ASSIGNED'
      and not exists (select 1 from public.hub_receipts hr where hr.reservation_id = res.reservation_id)
    order by res.expires_at, res.reservation_id
    limit greatest(coalesce(p_limit, 200), 1)
    for update of d, res skip locked
  loop
    update public.hub_reservations set reservation_status = 'EXPIRED'
     where reservation_id = r.reservation_id and reservation_status = 'ACTIVE';
    update public.donations set donation_status = 'SUBMITTED'
     where donation_id = r.donation_id and donation_status = 'HUB_ASSIGNED';
    insert into public.audit_events(actor_user_id, actor_role, entity_type, entity_id, event_type,
      previous_state, requested_state, resulting_state, reason_code, outcome, correlation_id,
      details, configuration_version)
    select null, 'SYSTEM', 'HUB_RESERVATION', r.reservation_id, 'EXPIRE_HUB_RESERVATION',
      'ACTIVE', 'EXPIRED', 'EXPIRED', 'RESERVATION_TIMEOUT', 'SUCCESS', r.reservation_id,
      jsonb_build_object('donation_id', r.donation_id, 'hub_id', r.hub_id), c.config_version
    from public.coordination_config c where c.singleton;
    insert into public.audit_events(actor_user_id, actor_role, entity_type, entity_id, event_type,
      previous_state, requested_state, resulting_state, reason_code, outcome, correlation_id,
      details, configuration_version)
    select null, 'SYSTEM', 'DONATION', r.donation_id, 'DONATION_STATUS_CHANGED',
      'HUB_ASSIGNED', 'SUBMITTED', 'SUBMITTED', 'RESERVATION_TIMEOUT', 'SUCCESS', r.reservation_id,
      jsonb_build_object('reservation_id', r.reservation_id, 'hub_id', r.hub_id), c.config_version
    from public.coordination_config c where c.singleton;
    v_n := v_n + 1;
  end loop;
  return v_n;
end
$$;


--
-- Name: finalize_route_resolution(uuid, bigint, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.finalize_route_resolution(p_case uuid, p_version bigint, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE actor text:=resolution_private.operator_key();payload jsonb:=jsonb_build_object('case',p_case,'version',p_version);prior jsonb;
 c resolution_private.cases%rowtype;b routing_private.bindings%rowtype;x record;obs jsonb;d jsonb;counterpart uuid;blocked text;result jsonb;
BEGIN
 PERFORM resolution_private.require_enabled(); prior:=resolution_private.receipt(actor,p_request,'FINALIZE',payload);IF prior IS NOT NULL THEN RETURN prior;END IF;
 c:=resolution_private.lock_case(p_case);
 PERFORM resolution_private.assert_test_scope(c.route_id);
 IF c.resolved_at IS NOT NULL THEN RAISE EXCEPTION 'TERMINAL_RESOLUTION_IMMUTABLE'; END IF;
 IF c.version IS DISTINCT FROM p_version THEN RAISE EXCEPTION 'CASE_VERSION_STALE'; END IF;
 SELECT * INTO STRICT b FROM routing_private.bindings WHERE route_id=c.route_id;
 IF b.closed_at IS NOT NULL OR b.started_at IS NULL OR resolution_private.manifest(c.route_id)<>c.manifest_digest
 OR (SELECT route_status FROM public.pickup_routes WHERE route_id=c.route_id)<>'IN_PROGRESS'
 OR NOT EXISTS(SELECT 1 FROM public.vehicles WHERE vehicle_id=b.vehicle_id AND ngo_user_id=c.ngo_id AND vehicle_version=b.vehicle_version)
 OR EXISTS(SELECT 1 FROM public.pickup_routes r WHERE r.route_id=c.route_id AND (r.vehicle_id<>b.vehicle_id OR r.ngo_user_id<>c.ngo_id OR r.validation_reference<>b.candidate_id::text))
 THEN RAISE EXCEPTION 'RESOLUTION_BINDING_DRIFT'; END IF;
 IF resolution_private.latest(p_case,NULL,c.ngo_id) IS DISTINCT FROM 'VEHICLE_RETURNED_TO_NGO_CONTROL' THEN RAISE EXCEPTION 'VEHICLE_ACCOUNTABILITY_REQUIRED'; END IF;
 FOR x IN SELECT ri.*,t.task_status,t.listing_id,it.consumed_at,it.collected_at FROM resolution_private.items ri JOIN public.pickup_tasks t USING(task_id) JOIN routing_private.items it ON it.task_id=t.task_id AND it.route_id=c.route_id WHERE ri.case_id=p_case ORDER BY it.ordinal LOOP
  obs:=routing_private.observe_task(x.task_id);
  IF obs IS NULL OR jsonb_array_length(obs->'donations')=0 THEN RAISE EXCEPTION 'SOURCE_SET_MISSING'; END IF;
  IF x.task_status='COLLECTED' AND x.collected_at IS NOT NULL AND obs->'claim'->>'claim_status'='COMPLETED' AND obs->'lease'->>'lease_status'='COMPLETED'
  AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(obs->'donations') z WHERE z->>'donation_status'<>'COLLECTED') THEN
   IF EXISTS(SELECT 1 FROM (SELECT DISTINCT ON(actor_id) assertion FROM resolution_private.evidence WHERE case_id=p_case AND task_id=x.task_id ORDER BY actor_id,version DESC) latest WHERE assertion<>'HANDOVER_TO_NGO_CONFIRMED') THEN RAISE EXCEPTION 'COLLECTED_CUSTODY_DISPUTED'; END IF;
   CONTINUE;
  END IF;
  IF x.initial_class='COLLECTED' THEN RAISE EXCEPTION 'COLLECTED_STATE_INCONSISTENT'; END IF;
  IF resolution_private.latest(p_case,x.task_id,c.ngo_id) IS DISTINCT FROM 'NO_HANDOVER_SOURCE_RETAINS_GOODS'
  OR resolution_private.latest(p_case,x.task_id,x.source_actor) IS DISTINCT FROM 'NO_HANDOVER_SOURCE_RETAINS_GOODS' THEN RAISE EXCEPTION 'MATCHING_TWO_PARTY_NO_HANDOVER_REQUIRED'; END IF;
  SELECT CASE WHEN l.source_type='DIRECT_DONATION' THEN dn.donor_user_id ELSE h.admin_user_id END INTO counterpart
  FROM public.listings l LEFT JOIN public.donations dn ON dn.donation_id=l.donation_id LEFT JOIN public.hub_batches hb ON hb.batch_id=l.batch_id LEFT JOIN public.community_hubs h ON h.hub_id=hb.hub_id WHERE l.listing_id=x.listing_id;
  IF counterpart IS DISTINCT FROM x.source_actor OR counterpart=c.ngo_id OR NOT EXISTS(SELECT 1 FROM public.user_profiles WHERE user_id=x.source_actor AND role=x.source_role) THEN RAISE EXCEPTION 'SOURCE_PARTICIPANT_DRIFT'; END IF;
  IF routing_private.task_digest(obs)<>x.observation_digest OR obs->'claim'->>'claim_status'<>'RECONCILIATION_REQUIRED'
  OR obs->'lease'->>'lease_status'<>'RECONCILIATION_REQUIRED' OR x.task_status NOT IN('PLANNED','DISPATCHED')
  OR NOT EXISTS(SELECT 1 FROM public.active_task_route_assignments WHERE task_id=x.task_id AND route_id=c.route_id)
  OR EXISTS(SELECT 1 FROM public.claim_reconciliation_evidence e JOIN public.claim_reconciliation_cases rc USING(case_id) WHERE rc.claim_id=x.claim_id AND e.handover_confirmed)
  THEN RAISE EXCEPTION 'CUSTODY_OR_OBSERVATION_CONFLICT'; END IF;
  IF obs->'listing'->>'listing_status'<>'CLAIMED' OR (obs->'listing'->>'listing_expires_at')::timestamptz<=clock_timestamp()
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(obs->'donations') z WHERE (z->>'availability_end')::timestamptz<=clock_timestamp()) THEN blocked:='UNSAFE_LISTING_VALIDITY'; END IF;
  IF jsonb_array_length(obs->'donations')=0 OR EXISTS(SELECT 1 FROM jsonb_array_elements(obs->'donations') z WHERE z->>'donation_status'<>CASE WHEN x.initial_class='DISPATCHED' THEN 'PICKUP_IN_PROGRESS' ELSE 'CLAIMED' END) THEN RAISE EXCEPTION 'SOURCE_CUSTODY_STATE_MISMATCH'; END IF;
 END LOOP;
 IF blocked IS NOT NULL THEN
  UPDATE resolution_private.cases SET status='MANUAL_REVIEW',version=version+1 WHERE case_id=p_case RETURNING * INTO c;
  PERFORM resolution_private.audit(c.route_id,p_case,'ROUTE_RESOLUTION_REVIEW_REQUIRED',p_request,jsonb_build_object('reason',blocked));
  RETURN resolution_private.save_receipt(actor,p_request,'FINALIZE',payload,jsonb_build_object('case_id',p_case,'status','MANUAL_REVIEW','reason',blocked,'version',c.version));
 END IF;
 FOR x IN SELECT ri.*,t.task_status,t.listing_id,l.source_type,it.collected_at FROM resolution_private.items ri JOIN public.pickup_tasks t USING(task_id) JOIN public.listings l USING(listing_id) JOIN routing_private.items it ON it.task_id=t.task_id AND it.route_id=c.route_id WHERE ri.case_id=p_case ORDER BY it.ordinal LOOP
  INSERT INTO resolution_private.releases SELECT p_case,x.task_id,to_jsonb(a),CASE WHEN x.task_status='COLLECTED' THEN 'RETAINED_COLLECTED' ELSE 'NO_HANDOVER_RELEASED' END,clock_timestamp() FROM public.active_task_route_assignments a WHERE a.task_id=x.task_id AND a.route_id=c.route_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ACTIVE_ASSIGNMENT_MISSING'; END IF;
  IF x.task_status<>'COLLECTED' THEN
   INSERT INTO resolution_private.permits VALUES(x.task_id,p_case,pg_current_xact_id()) ON CONFLICT(task_id) DO UPDATE SET case_id=excluded.case_id,transaction_id=excluded.transaction_id;
   PERFORM public.geolock_transition_listing_donations(x.listing_id,CASE WHEN x.initial_class='DISPATCHED' THEN 'PICKUP_IN_PROGRESS' ELSE 'CLAIMED' END,CASE WHEN x.source_type='DIRECT_DONATION' THEN 'AVAILABLE' ELSE 'BATCHED' END,x.claim_id,p_request,'ROUTE_RESOLUTION_NO_HANDOVER');
   UPDATE public.pickup_tasks SET task_status='STALE' WHERE task_id=x.task_id;
   UPDATE public.donation_claims SET claim_status='RELEASED',closed_at=clock_timestamp(),close_reason='ROUTE_INTERRUPTED_NO_HANDOVER' WHERE claim_id=x.claim_id;
   UPDATE public.claim_leases SET lease_status='RELEASED',closed_at=clock_timestamp(),release_reason='ROUTE_INTERRUPTED_NO_HANDOVER' WHERE claim_id=x.claim_id;
   UPDATE public.listings SET listing_status='AVAILABLE',listing_version=listing_version+1 WHERE listing_id=x.listing_id;
   UPDATE public.claim_reconciliation_cases SET case_status='RESOLVED_RELEASED',resolved_at=clock_timestamp(),resolution_reason='ROUTE_INTERRUPTED_NO_HANDOVER' WHERE claim_id=x.claim_id AND case_status IN('OPEN','MANUAL_REVIEW');
   PERFORM resolution_private.audit(c.route_id,p_case,'CLAIM_RESOLVED_NO_HANDOVER',p_request,jsonb_build_object('claim_id',x.claim_id,'task_id',x.task_id));
  END IF;
 END LOOP;
 DELETE FROM public.active_task_route_assignments WHERE route_id=c.route_id;
 UPDATE routing_private.items SET released_at=clock_timestamp(),release_xid=pg_current_xact_id() WHERE route_id=c.route_id;
 UPDATE routing_private.bindings SET closed_at=clock_timestamp() WHERE route_id=c.route_id;
 INSERT INTO resolution_private.finalizations VALUES(c.route_id,p_case,pg_current_xact_id());
 UPDATE resolution_private.cases SET status='RESOLVED',resolved_at=clock_timestamp(),version=version+1 WHERE case_id=p_case RETURNING * INTO c;
 UPDATE public.pickup_routes SET route_status='ABANDONED' WHERE route_id=c.route_id;
 PERFORM resolution_private.audit(c.route_id,p_case,'ROUTE_ASSIGNMENTS_RELEASED',p_request,jsonb_build_object('route_manifest_digest',c.manifest_digest));
 PERFORM resolution_private.audit(c.route_id,p_case,'ROUTE_ABANDONED_RECONCILED',p_request,jsonb_build_object('version',c.version));
 result:=jsonb_build_object('contract','geolock.route-resolution.v1','case_id',p_case,'route_id',c.route_id,'status','RESOLVED','route_status','ABANDONED','version',c.version);
 RETURN resolution_private.save_receipt(actor,p_request,'FINALIZE',payload,result);
END $$;


--
-- Name: freeze_routing_graph(uuid, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.freeze_routing_graph(p_request uuid, p_snapshot text, p_speed_profile text, p_precision_policy text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE id uuid; old routing_private.graphs%rowtype; nd jsonb; ed jsonb; BEGIN
 PERFORM routing_private.worker('geolock_graph_worker');
 LOCK TABLE public.road_network_nodes,public.road_network_edges,public.road_network_coverage IN SHARE MODE;
 SELECT * INTO old FROM routing_private.graphs WHERE request_id=p_request;
 IF FOUND THEN
  IF ROW(old.coverage_snapshot,old.speed_profile,old.precision_policy) IS DISTINCT FROM ROW(p_snapshot,p_speed_profile,p_precision_policy) THEN RAISE EXCEPTION 'REQUEST_CONFLICT'; END IF;
  RETURN old.graph_id;
 END IF;
 IF p_request IS NULL OR nullif(btrim(p_speed_profile),'') IS NULL OR p_precision_policy IS DISTINCT FROM 'EXACT_MAX_6_DECIMALS'
 OR NOT EXISTS(SELECT 1 FROM public.road_network_coverage WHERE network_snapshot_id=p_snapshot AND active_flag AND dataset_kind='OPERATIONAL' AND approved_at IS NOT NULL)
 THEN RAISE EXCEPTION 'APPROVED_GRAPH_REQUIRED'; END IF;
 nd:=routing_private.network_digest('road_network_nodes','osm_node_id');
 ed:=routing_private.network_digest('road_network_edges','edge_id');
 INSERT INTO routing_private.graphs(request_id,coverage_snapshot,content_digest,speed_profile,precision_policy,node_count,edge_count)
 VALUES(p_request,p_snapshot,routing_private.hash(jsonb_build_array(nd,ed)),p_speed_profile,p_precision_policy,(nd->>'count')::bigint,(ed->>'count')::bigint) RETURNING graph_id INTO id;
 RETURN id;
END $$;


--
-- Name: geolock_active_road_snapshot(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_active_road_snapshot() RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select network_snapshot_id from public.road_network_coverage
   where active_flag and dataset_kind = 'OPERATIONAL' and approved_at is not null
   limit 1
$$;


--
-- Name: geolock_app_capabilities(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_app_capabilities() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $_$
declare
  v_user uuid := auth.uid();
  v_road_node_resolution boolean := false;
  v_config_version text;
begin
  if v_user is null then
    raise exception 'UNAUTHENTICATED';
  end if;

  if to_regclass('public.road_network_nodes') is not null
     and to_regclass('public.road_network_coverage') is not null then
    begin
      execute $query$
        select exists (
          select 1
          from public.road_network_nodes as n
          join public.road_network_coverage as c using (network_snapshot_id)
          where n.active_flag
            and c.active_flag
            and c.dataset_kind = 'OPERATIONAL'
            and c.approved_at is not null
            and extensions.st_covers(
              c.coverage_area,
              extensions.st_setsrid(
                extensions.st_makepoint(n.longitude, n.latitude), 4326
              )
            )
        )
      $query$
      into v_road_node_resolution;
    exception
      when undefined_table or undefined_column or undefined_function then
        v_road_node_resolution := false;
    end;
  end if;

  select c.config_version
    into v_config_version
    from public.coordination_config as c
   where c.singleton;

  return jsonb_build_object(
    'ngo_location_registration', 'AUTO_VALIDATED',
    'location_picker', 'GOOGLE_MAPS',
    'road_node_resolution', v_road_node_resolution,
    'configuration_version', v_config_version
  );
end;
$_$;


--
-- Name: geolock_assert_donation_lifecycle(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_assert_donation_lifecycle(p_donation uuid) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_d public.donations%rowtype; v_l public.listings%rowtype;
  v_b public.hub_batches%rowtype;
begin
  select * into v_d from public.donations where donation_id=p_donation;
  if not found then return; end if;
  if v_d.collection_path is null or v_d.total_weight_kg is null or v_d.total_weight_kg<=0
    or (v_d.collection_path='DIRECT_PICKUP') is distinct from (v_d.total_weight_kg>=10)
    or (v_d.collection_path='DIRECT_PICKUP' and v_d.donation_status in ('SUBMITTED','HUB_ASSIGNED','AT_HUB','BATCHED'))
    or (v_d.collection_path='HUB_COLLECTION' and v_d.donation_status='AVAILABLE') then
    raise exception 'DONATION_FINALIZATION_REQUIRED: %',p_donation;
  end if;
  if v_d.donation_status in ('CANCELLED','SUBMITTED','HUB_ASSIGNED','AT_HUB') then return; end if;
  if v_d.collection_path='DIRECT_PICKUP' then
    select * into v_l from public.listings where donation_id=p_donation and source_type='DIRECT_DONATION';
  else
    select b.* into v_b from public.hub_batches b join public.hub_batch_members m using(batch_id)
      where m.donation_id=p_donation and m.membership_status='ACTIVE';
    if not found or v_b.batch_status<>(case when v_d.donation_status='COLLECTED' then 'COLLECTED' else 'PUBLISHED' end)
      or (select count(*) from public.hub_batch_members m
        where m.batch_id=v_b.batch_id and m.membership_status='ACTIVE')<>v_b.batch_donation_count
      or exists(select 1 from public.hub_batch_members m join public.donations d using(donation_id)
        where m.batch_id=v_b.batch_id and m.membership_status='ACTIVE'
          and (d.donation_status<>v_d.donation_status or d.collection_path<>'HUB_COLLECTION'))
      or exists(select 1 from public.hub_batch_members m where m.batch_id=v_b.batch_id
        and m.membership_status='ACTIVE' and not exists(select 1 from public.hub_inventory hi
          where hi.donation_id=m.donation_id and hi.hub_id=v_b.hub_id
            and hi.inventory_status=case when v_d.donation_status='COLLECTED' then 'COLLECTED' else 'BATCHED' end)) then
      raise exception 'BATCH_DONATION_SET_INCONSISTENT: %',p_donation;
    end if;
    select * into v_l from public.listings where batch_id=v_b.batch_id and source_type='HUB_BATCH';
  end if;
  if v_l.listing_id is null then raise exception 'DONATION_LISTING_REQUIRED: %',p_donation; end if;
  if v_d.donation_status in ('AVAILABLE','BATCHED') then
    if (v_l.listing_status<>'AVAILABLE' AND NOT routing_private.coord_expired_released_listing(v_l.listing_id)) or exists(select 1 from public.donation_claims c
      where c.listing_id=v_l.listing_id and c.claim_status in ('ACTIVE','RECONCILIATION_REQUIRED')) then
      raise exception 'AVAILABLE_DONATION_COORDINATION_MISMATCH: %',p_donation;
    end if;
  elsif v_d.donation_status='COLLECTED' then
    if v_l.listing_status<>'CLOSED' or not exists(
      select 1 from public.donation_claims c join public.claim_leases le using(claim_id)
      join public.pickup_tasks t using(claim_id)
      where c.listing_id=v_l.listing_id and t.listing_id=v_l.listing_id
        and c.claim_status='COMPLETED' and le.lease_status='COMPLETED' and t.task_status='COLLECTED') then
      raise exception 'COLLECTED_DONATION_COORDINATION_MISMATCH: %',p_donation;
    end if;
  elsif v_d.donation_status in ('CLAIMED','PICKUP_IN_PROGRESS') then
    if v_l.listing_status<>'CLAIMED' or not exists(
      select 1 from public.donation_claims c join public.claim_leases le using(claim_id)
      join public.pickup_tasks t using(claim_id)
      where c.listing_id=v_l.listing_id and t.listing_id=v_l.listing_id
        and c.claim_status in ('ACTIVE','RECONCILIATION_REQUIRED') and le.lease_status=c.claim_status
        and ((v_d.donation_status='CLAIMED' and t.task_status in ('CONFIRMED','PLANNED'))
          or (v_d.donation_status='PICKUP_IN_PROGRESS' and t.task_status='DISPATCHED'))) then
      raise exception 'CLAIMED_DONATION_COORDINATION_MISMATCH: %',p_donation;
    end if;
  end if;
end;
$$;


--
-- Name: geolock_assert_donor_hub_choice(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_assert_donor_hub_choice(p_donation uuid) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_donation public.donations%rowtype; v_latest public.hub_reservations%rowtype;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select d.* into v_donation from public.donations d
  where d.donation_id = p_donation and d.donor_user_id = auth.uid();
  if not found then raise exception 'DONATION_NOT_FOUND_OR_FORBIDDEN'; end if;
  if v_donation.collection_path <> 'HUB_COLLECTION'
     or v_donation.donation_status not in ('SUBMITTED','HUB_ASSIGNED') then
    raise exception 'DONATION_NOT_HUB_ELIGIBLE';
  end if;
  if v_donation.donation_status = 'HUB_ASSIGNED' then
    select * into v_latest from public.hub_reservations r
    where r.donation_id = p_donation order by r.reserved_at desc, r.reservation_id desc limit 1;
    if v_latest.reservation_id is null or exists(select 1 from public.hub_reservations r
        where r.donation_id = p_donation and r.reservation_status in ('RELEASED','CONSUMED'))
      or exists(select 1 from public.hub_reservations r where r.donation_id = p_donation
          and r.reservation_status = 'EXPIRED' and r.expires_at > clock_timestamp())
      or (select count(*) from public.hub_reservations r
          where r.donation_id = p_donation and r.reservation_status = 'ACTIVE') > 1
      or (v_latest.reservation_status = 'EXPIRED' and exists(
          select 1 from public.hub_reservations r where r.donation_id = p_donation
            and r.reservation_status = 'ACTIVE'))
      or not (v_latest.reservation_status = 'EXPIRED'
        or (v_latest.reservation_status = 'ACTIVE' and v_latest.expires_at <= statement_timestamp()))
    then raise exception 'HUB_RESERVATION_NOT_EXPIRED'; end if;
  end if;
  if exists (select 1 from public.hub_receipts r where r.donation_id = p_donation)
     or exists (select 1 from public.hub_inventory i where i.donation_id = p_donation)
     or exists (select 1 from public.hub_batch_members m
                where m.donation_id = p_donation and m.membership_status = 'ACTIVE') then
    raise exception 'DONATION_HAS_PHYSICAL_CUSTODY';
  end if;
  if exists (select 1 from public.hub_reservations r where r.donation_id = p_donation
             and r.reservation_status = 'ACTIVE' and r.expires_at > statement_timestamp()) then
    raise exception 'HUB_RESERVATION_STILL_ACTIVE';
  end if;
end $$;


--
-- Name: geolock_assert_hub_spacing(uuid, double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_assert_hub_spacing(p_hub uuid, p_lat double precision, p_lon double precision) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
begin
  if exists (select 1 from public.community_hubs h
             where h.hub_id is distinct from p_hub
               and extensions.ST_DWithin(
                 extensions.ST_SetSRID(extensions.ST_MakePoint(p_lon, p_lat), 4326)::extensions.geography,
                 extensions.ST_SetSRID(extensions.ST_MakePoint(h.longitude, h.latitude), 4326)::extensions.geography,
                 200)) then
    raise exception 'HUB_TOO_CLOSE_TO_EXISTING_HUB';
  end if;
end $$;


--
-- Name: geolock_assert_my_hub(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_assert_my_hub(p_hub uuid) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists (select 1 from public.community_hubs h
                 where h.hub_id = p_hub and h.admin_user_id = auth.uid()) then
    raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN';
  end if;
end $$;


--
-- Name: geolock_assign_donation_item_position(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_assign_donation_item_position() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if new.item_position is null then
    select coalesce(max(i.item_position), 0) + 1 into new.item_position
      from public.donation_items i where i.donation_id = new.donation_id;
  end if;
  return new;
end;
$$;


--
-- Name: geolock_assign_road_node(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_assign_road_node() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_node text;
begin
  if tg_table_name = 'donations' then
    select node_id into v_node from public.geolock_resolve_road_node(new.latitude, new.longitude);
    new.pickup_road_node_id := v_node;
  elsif tg_table_name = 'listings' then
    select node_id into v_node
      from public.geolock_resolve_road_node(new.pickup_latitude, new.pickup_longitude);
    new.pickup_road_node_id := v_node;
  elsif tg_table_name = 'community_hubs' then
    select node_id into v_node from public.geolock_resolve_road_node(new.latitude, new.longitude);
    new.road_node_id := v_node;
  end if;
  return new;
end $$;


--
-- Name: geolock_assign_vehicle_depot(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_assign_vehicle_depot() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
  select n.road_node_id into new.depot_road_node_id
    from public.ngo_profiles n
   where n.user_id = new.ngo_user_id and n.location_verified_at is not null;
  return new;
end $$;


--
-- Name: geolock_backfill_road_nodes(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_backfill_road_nodes() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_hubs integer; v_listings integer; v_donations integer; v_ngos integer := 0;
  v_rows integer; r record;
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and session_user not in ('postgres', 'supabase_admin') then
    raise exception 'TRUSTED_OPERATOR_ONLY';
  end if;

  update public.community_hubs set road_node_id = null;   -- trigger re-resolves
  get diagnostics v_hubs = row_count;

  update public.donations d
     set pickup_road_node_id = r2.node_id
    from public.donations d2
    left join lateral public.geolock_resolve_road_node(d2.latitude, d2.longitude) r2 on true
   where d.donation_id = d2.donation_id
     -- READY_FOR_PICKUP previously included claimed direct donations. Tasks
     -- retain their listing-node snapshot; do not rewrite tasks or route stops.
     and (d.donation_status in ('SUBMITTED','AVAILABLE','HUB_ASSIGNED')
       or (d.donation_status='CLAIMED' and d.collection_path='DIRECT_PICKUP'))
     and d.pickup_road_node_id is distinct from r2.node_id;
  get diagnostics v_donations = row_count;

  update public.listings l
     set pickup_road_node_id = r2.node_id
    from public.listings l2
    left join lateral public.geolock_resolve_road_node(l2.pickup_latitude, l2.pickup_longitude) r2 on true
   where l.listing_id = l2.listing_id
     and l.listing_status = 'AVAILABLE'
     and l.pickup_road_node_id is distinct from r2.node_id;
  get diagnostics v_listings = row_count;

  -- Re-check verified NGOs against the new snapshot (verification is kept only
  -- if the stored location still snaps within 500 m).
  for r in select n.user_id, n.latitude, n.longitude from public.ngo_profiles n
            where n.location_verified_at is not null loop
    update public.ngo_profiles
       set road_node_id = (select x.node_id from public.geolock_resolve_road_node(r.latitude, r.longitude) x)
     where user_id = r.user_id;
    update public.vehicles set depot_road_node_id = null where ngo_user_id = r.user_id;
    perform public.geolock_refresh_ngo_road_eligibility(r.user_id);
    v_ngos := v_ngos + 1;
  end loop;
  select count(*) into v_rows from public.ngo_listing_road_eligibility;

  return jsonb_build_object('hubs_rechecked', v_hubs, 'donations_changed', v_donations,
    'listings_changed', v_listings, 'ngos_rechecked', v_ngos, 'eligibility_rows', v_rows);
end $$;


--
-- Name: geolock_donation_hub_routes(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_donation_hub_routes(p_donation uuid) RETURNS TABLE(hub_id uuid, road_km double precision)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_d public.donations%rowtype; v_radius integer;
begin
  select * into v_d from public.donations where donation_id = p_donation;
  select geofence_radius_m into v_radius from public.coordination_config where singleton;
  if v_d.donation_id is null or v_d.pickup_road_node_id is null or v_radius is null
     or public.geolock_active_road_snapshot() is null then
    return;
  end if;
  return query
  with hubs as (
    select h.hub_id, h.road_node_id
      from public.community_hubs h
     where h.active_flag and h.road_node_id is not null
       and extensions.ST_DWithin(
             extensions.ST_SetSRID(extensions.ST_MakePoint(h.longitude, h.latitude), 4326)::extensions.geography,
             extensions.ST_SetSRID(extensions.ST_MakePoint(v_d.longitude, v_d.latitude), 4326)::extensions.geography,
             v_radius)
  ), costs as materialized (
    select * from public.geolock_road_costs(
      array[v_d.pickup_road_node_id::bigint],
      array(select distinct x.road_node_id::bigint from hubs x),
      v_d.latitude, v_d.longitude, v_radius)
  )
  select x.hub_id, k.road_km
    from hubs x join costs k on k.target_node = x.road_node_id::bigint;
end $$;


--
-- Name: geolock_hub_candidates(uuid, timestamp with time zone, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_hub_candidates(p_donation uuid, p_at timestamp with time zone, p_day date) RETURNS TABLE(hub_id uuid, hub_name text, address_text text, latitude double precision, longitude double precision, capacity_kg numeric, stored_kg numeric, reserved_kg numeric, available_capacity_kg numeric, road_km double precision, operating_hours jsonb, open_minutes_on_day numeric, closes_at timestamp with time zone, utilisation_ratio numeric, capacity_pressure numeric, feasible boolean, reasons text[])
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_d public.donations%rowtype; v_radius integer; v_day_start timestamptz;
begin
  select * into v_d from public.donations where donation_id = p_donation;
  select geofence_radius_m into v_radius from public.coordination_config where singleton;
  if v_d.donation_id is null or v_d.latitude is null or v_d.total_weight_kg is null then return; end if;
  v_day_start := p_day::timestamp at time zone 'Asia/Kuala_Lumpur';
  return query
  with near as (
    select h.* from public.community_hubs h
    where extensions.ST_DWithin(
      extensions.ST_SetSRID(extensions.ST_MakePoint(h.longitude, h.latitude), 4326)::extensions.geography,
      extensions.ST_SetSRID(extensions.ST_MakePoint(v_d.longitude, v_d.latitude), 4326)::extensions.geography,
      v_radius)
  ), routes as (
    select * from public.geolock_donation_hub_routes(p_donation)
  ), usage as (
    select n.hub_id,
      coalesce((select sum(hr.received_weight_kg)
        from public.hub_inventory hi join public.hub_receipts hr using (donation_id)
        where hi.hub_id = n.hub_id
          and hi.inventory_status in ('STORED','BATCHED','RECONCILIATION_REQUIRED')), 0) as stored,
      -- Every booking that still holds space now counts, whatever day it is for.
      coalesce((select sum(r.reserved_weight_kg) from public.hub_reservations r
        where r.hub_id = n.hub_id and r.reservation_status = 'ACTIVE' and r.expires_at > p_at
          and r.donation_id <> p_donation
          and not exists (select 1 from public.hub_receipts hr where hr.reservation_id = r.reservation_id)), 0) as reserved
    from near n
  ), checks as (
    select n.*, u.stored, u.reserved, rt.road_km as km,
      public.geolock_hub_last_close(n.operating_hours, p_day) as close_at,
      public.geolock_hub_open_minutes(n.operating_hours, greatest(p_at, v_day_start),
        public.geolock_hub_last_close(n.operating_hours, p_day)) as open_min,
      n.capacity_kg - u.stored - u.reserved as remaining,
      not exists (select 1 from public.donation_items i
        where i.donation_id = p_donation
          and not exists (select 1 from public.hub_accepted_categories a
                          where a.hub_id = n.hub_id and a.category_id = i.category_id)) as category_ok
    from near n join usage u using (hub_id) left join routes rt using (hub_id)
  )
  select c.hub_id, c.hub_name, c.address_text, c.latitude, c.longitude, c.capacity_kg,
    c.stored, c.reserved, greatest(0, c.remaining)::numeric, c.km, c.operating_hours,
    coalesce(c.open_min, 0), c.close_at,
    case when c.capacity_kg > 0 then round(c.stored / c.capacity_kg, 4) end,
    case when c.remaining > 0 then round(v_d.total_weight_kg / c.remaining, 4) end,
    cardinality(r.reasons) = 0, r.reasons
  from checks c,
  lateral (select array_remove(array[
      case when not c.active_flag then 'HUB_INACTIVE' end,
      case when not public.geolock_hub_is_verified(c.hub_id) then 'HUB_NOT_VERIFIED' end,
      case when c.km is null then 'NO_ROAD_ROUTE' end,
      case when not c.category_ok then 'CATEGORY_NOT_ACCEPTED' end,
      case when c.capacity_kg <= 0 or c.stored < 0 or c.reserved < 0 or c.remaining < 0
           then 'CAPACITY_STATE_INVALID'
           when v_d.total_weight_kg > c.remaining then 'INSUFFICIENT_CAPACITY' end,
      case when not public.geolock_valid_operating_hours(c.operating_hours) then 'HOURS_NOT_SET'
           when coalesce(c.open_min, 0) < public.geolock_min_handover_minutes()
           then 'HUB_CLOSED_ON_DROPOFF_DAY' end
    ], null) as reasons) r;
end $$;


--
-- Name: geolock_hub_dropoff_status(text, timestamp with time zone, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_hub_dropoff_status(p_status text, p_expires_at timestamp with time zone, p_received boolean) RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
  select case
    when p_received then 'RECEIVED'
    when p_status = 'ACTIVE' and p_expires_at > statement_timestamp() then 'AWAITING'
    when p_status in ('ACTIVE','EXPIRED') then 'EXPIRED'
    when p_status = 'RELEASED' then 'CANCELLED'
    else p_status end
$$;


--
-- Name: geolock_hub_is_verified(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_hub_is_verified(p_hub uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  select exists (select 1 from public.community_hubs h
                 join public.hub_admin_profiles p on p.user_id = h.admin_user_id
                 where h.hub_id = p_hub and p.verified_at is not null)
$$;


--
-- Name: geolock_hub_last_close(jsonb, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_hub_last_close(p_hours jsonb, p_day date) RETURNS timestamp with time zone
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  select max(case when iv->>'close' = '24:00'
                  then (p_day + 1)::timestamp at time zone 'Asia/Kuala_Lumpur'
                  else (p_day + (iv->>'close')::time) at time zone 'Asia/Kuala_Lumpur' end)
  from jsonb_array_elements(
         case when public.geolock_valid_operating_hours(p_hours)
              then coalesce(p_hours -> to_char(p_day, 'dy'), '[]'::jsonb)
              else '[]'::jsonb end) iv
$$;


--
-- Name: geolock_hub_location_sync(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_hub_location_sync() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
begin
  if (new.latitude, new.longitude, new.address_text)
       is distinct from (old.latitude, old.longitude, old.address_text) then
    perform public.geolock_assert_hub_spacing(new.hub_id, new.latitude, new.longitude);
    update public.hub_admin_profiles p
       set hub_address = new.address_text, latitude = new.latitude, longitude = new.longitude
     where p.user_id = new.admin_user_id;
  end if;
  return new;
end $$;


--
-- Name: geolock_hub_open_minutes(jsonb, timestamp with time zone, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_hub_open_minutes(p_hours jsonb, p_from timestamp with time zone, p_to timestamp with time zone) RETURNS numeric
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  select case when not public.geolock_valid_operating_hours(p_hours) or p_to <= p_from then 0
  else coalesce((
    select sum(greatest(0, extract(epoch from (least(x.e, p_to) - greatest(x.s, p_from))) / 60))
    from generate_series((p_from at time zone 'Asia/Kuala_Lumpur')::date - 1,
                         (p_to at time zone 'Asia/Kuala_Lumpur')::date, interval '1 day') d,
         jsonb_array_elements(coalesce(p_hours -> to_char(d, 'dy'), '[]'::jsonb)) iv,
         lateral (select (d::date + (iv->>'open')::time) at time zone 'Asia/Kuala_Lumpur' as s,
                         case when iv->>'close' = '24:00'
                              then (d::date + 1)::timestamp at time zone 'Asia/Kuala_Lumpur'
                              else (d::date + (iv->>'close')::time) at time zone 'Asia/Kuala_Lumpur'
                         end as e) x), 0)::numeric
  end
$$;


--
-- Name: geolock_hub_reference(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_hub_reference(p_reservation uuid) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$ select upper(substr(replace(p_reservation::text, '-', ''), 1, 6)) $$;


--
-- Name: geolock_listing_eligibility_ready(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_listing_eligibility_ready(p_listing uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  -- Only historical non-AVAILABLE rows retain generation zero. Republishing
  -- them bumps the generation and queues work before they can be claimed.
  select exists(select 1 from public.listings legacy
    where legacy.listing_id=p_listing and legacy.eligibility_generation=0)
  or exists(
    select 1 from public.listings l join public.listing_eligibility_refresh_jobs j
      on j.listing_id=l.listing_id and j.eligibility_generation=l.eligibility_generation
     where l.listing_id=p_listing and j.job_status='COMPLETED'
       and j.expected_road_node_id=l.pickup_road_node_id
       and j.expected_snapshot_id=public.geolock_active_road_snapshot()
  )
$$;


--
-- Name: geolock_listing_eligibility_trigger(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_listing_eligibility_trigger() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_snapshot text;
begin
  if tg_op='UPDATE' then
    if new.eligibility_generation=old.eligibility_generation then return null; end if;
  end if;
  delete from public.ngo_listing_road_eligibility where listing_id=new.listing_id;
  -- Do not lock old queue rows here: workers lock queue before listing, while
  -- this trigger already holds listing. Workers supersede old generations.
  if new.listing_status='AVAILABLE' then
    select c.network_snapshot_id into v_snapshot from public.road_network_coverage c
     where c.active_flag and c.dataset_kind='OPERATIONAL' and c.approved_at is not null
       and c.max_snap_distance_m=500 for share;
    if v_snapshot is null then raise exception 'OPERATIONAL_ROAD_COVERAGE_UNAVAILABLE'; end if;
    insert into public.listing_eligibility_refresh_jobs(
      listing_id,eligibility_generation,expected_road_node_id,expected_snapshot_id)
    values(new.listing_id,new.eligibility_generation,new.pickup_road_node_id,v_snapshot);
  end if;
  return null;
end;
$$;


--
-- Name: geolock_lock_listing_donations(uuid, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_lock_listing_donations(p_listing uuid, p_states text[]) RETURNS boolean
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_l public.listings%rowtype; v_b public.hub_batches%rowtype;
  v_id uuid; v_count integer:=0; v_ok boolean:=true; v_d public.donations%rowtype;
begin
  select * into v_l from public.listings where listing_id=p_listing for no key update;
  if not found then return false; end if;
  if v_l.source_type='DIRECT_DONATION' then
    select * into v_d from public.donations where donation_id=v_l.donation_id for update;
    return coalesce(found and v_d.collection_path='DIRECT_PICKUP' and v_d.donation_status=any(p_states),false);
  end if;
  if v_l.source_type<>'HUB_BATCH' then return false; end if;
  select * into v_b from public.hub_batches where batch_id=v_l.batch_id for update;
  if not found or v_b.batch_status not in ('PUBLISHED','COLLECTED') then return false; end if;
  -- Membership is immutable once published, and its parent batch is now locked.
  for v_id in select m.donation_id from public.hub_batch_members m
    where m.batch_id=v_l.batch_id and m.membership_status='ACTIVE' order by m.donation_id
  loop
    v_count:=v_count+1;
    select * into v_d from public.donations where donation_id=v_id for update;
    if not found or v_d.collection_path<>'HUB_COLLECTION'
      or not (v_d.donation_status=any(p_states)) then v_ok:=false; end if;
  end loop;
  -- Lock inventory in the same UUID order after locking the entire donation set.
  for v_id in select m.donation_id from public.hub_batch_members m
    where m.batch_id=v_l.batch_id and m.membership_status='ACTIVE' order by m.donation_id
  loop
    perform 1 from public.hub_inventory hi where hi.donation_id=v_id
      and hi.hub_id=v_b.hub_id
      and (hi.inventory_status='BATCHED'
        or ('COLLECTED'=any(p_states) and hi.inventory_status in ('COLLECTED','RECONCILIATION_REQUIRED'))) for update;
    if not found then v_ok:=false; end if;
  end loop;
  return v_ok and v_count>0 and v_count=v_b.batch_donation_count;
end;
$$;


--
-- Name: geolock_min_handover_minutes(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_min_handover_minutes() RETURNS integer
    LANGUAGE sql IMMUTABLE
    AS $$ select 30 $$;


--
-- Name: geolock_ngo_eligibility_ready(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_ngo_eligibility_ready(p_ngo uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
  select coalesce((
    select case
      when n.location_generation=0 then true
      -- A non-legacy location generation without its atomic queue row is not
      -- ready. This is a fail-closed guard for manual corruption/partial repair.
      when not exists(select 1 from public.ngo_eligibility_refresh_jobs j
        where j.ngo_user_id=n.user_id and j.location_generation=n.location_generation) then false
      when exists(select 1 from public.ngo_eligibility_refresh_jobs j
        where j.ngo_user_id=n.user_id and j.location_generation=n.location_generation
          and (j.job_status in ('PENDING','PROCESSING')
            or (j.job_status='FAILED' and j.attempt_count<3))) then false
      when exists(select 1 from public.ngo_eligibility_refresh_jobs j
        where j.ngo_user_id=n.user_id and j.location_generation=n.location_generation
          and (j.job_status='SUPERSEDED'
            or (j.job_status='FAILED' and j.attempt_count>=3))) then false
      else true
    end
    from public.ngo_profiles n where n.user_id=p_ngo
      and n.active_flag and n.location_verified_at is not null and n.road_node_id is not null
  ),false)
$$;


--
-- Name: geolock_ngo_listing_road_check(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_ngo_listing_road_check(p_ngo uuid, p_listing uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_n public.ngo_profiles%rowtype; v_l public.listings%rowtype;
  v_radius integer; v_km double precision; v_outcome text; v_snapshot text;
begin
  -- claim_listing already holds NGO FOR SHARE, then listing FOR NO KEY UPDATE.
  -- Do not let on-demand routing bypass pending/failed/stale queue generations.
  if not public.geolock_ngo_eligibility_ready(p_ngo)
     or not public.geolock_listing_eligibility_ready(p_listing) then
    return jsonb_build_object('outcome','ELIGIBILITY_UNDETERMINED');
  end if;
  select * into v_n from public.ngo_profiles where user_id = p_ngo;
  select * into v_l from public.listings where listing_id = p_listing;
  select geofence_radius_m into v_radius from public.coordination_config where singleton;
  if v_n.user_id is null or v_n.location_verified_at is null
     or v_n.latitude is null or v_n.longitude is null then
    return jsonb_build_object('outcome', 'ELIGIBILITY_UNDETERMINED');
  end if;
  v_snapshot := public.geolock_active_road_snapshot();
  if routing_private.claim_eligibility_search_radius(v_snapshot, v_radius) is null
     or v_n.road_node_id is null or v_l.pickup_road_node_id is null then
    return jsonb_build_object('outcome', 'ELIGIBILITY_UNDETERMINED');
  end if;

  select e.outcome, e.road_distance_km into v_outcome, v_km
    from public.ngo_listing_road_eligibility e
   where e.ngo_user_id = p_ngo and e.listing_id = p_listing
     and e.network_snapshot_id = v_snapshot
     and e.ngo_road_node_id = v_n.road_node_id
     and e.listing_road_node_id = v_l.pickup_road_node_id
     and e.geofence_radius_m = v_radius;
  if not found then
    perform public.geolock_refresh_listing_road_eligibility(p_listing, p_ngo);
    select e.outcome, e.road_distance_km into v_outcome, v_km
      from public.ngo_listing_road_eligibility e
     where e.ngo_user_id = p_ngo and e.listing_id = p_listing
       and e.network_snapshot_id = v_snapshot
       and e.ngo_road_node_id = v_n.road_node_id
       and e.listing_road_node_id = v_l.pickup_road_node_id
       and e.geofence_radius_m = v_radius;
  end if;
  if public.geolock_active_road_snapshot() is distinct from v_snapshot then
    return jsonb_build_object('outcome', 'ELIGIBILITY_UNDETERMINED');
  end if;
  return jsonb_build_object('outcome', coalesce(v_outcome, 'ELIGIBILITY_UNDETERMINED'),
                            'road_distance_km', round(v_km::numeric, 3));
end $$;


--
-- Name: geolock_normalise_phone(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_normalise_phone(p_phone text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$ select nullif(regexp_replace(coalesce(p_phone, ''), '[\s()-]', '', 'g'), '') $$;


--
-- Name: geolock_prepare_listing_eligibility(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_prepare_listing_eligibility() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    AS $$
declare v_snapshot text; v_node text; v_distance double precision; v_resolved text;
  v_refresh boolean;
begin
  if tg_op='INSERT' then
    new.eligibility_generation:=1;
    v_refresh:=true;
  else
    v_refresh:=new.pickup_latitude is distinct from old.pickup_latitude
      or new.pickup_longitude is distinct from old.pickup_longitude
      or new.pickup_road_node_id is distinct from old.pickup_road_node_id
      or (new.listing_status='AVAILABLE' and old.listing_status<>'AVAILABLE');
    new.eligibility_generation:=old.eligibility_generation;
    if v_refresh then new.eligibility_generation:=old.eligibility_generation+1; end if;
  end if;
  if v_refresh then
    select c.network_snapshot_id into v_snapshot from public.road_network_coverage c
     where c.active_flag and c.dataset_kind='OPERATIONAL' and c.approved_at is not null
       and c.max_snap_distance_m=500 for share;
    select r.node_id,r.snap_distance_m,r.snapshot_id into v_node,v_distance,v_resolved
      from public.geolock_resolve_road_node(new.pickup_latitude,new.pickup_longitude) r;
    if v_snapshot is null or v_node is null or v_distance is null or v_distance<0
       or v_distance>500 or v_resolved is distinct from v_snapshot then
      raise exception 'LISTING_LOCATION_NOT_ROUTABLE';
    end if;
    -- Always replace client-supplied road nodes, including UPDATE/republication.
    new.pickup_road_node_id:=v_node;
  end if;
  return new;
end;
$$;


--
-- Name: geolock_refresh_listing_road_eligibility(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_refresh_listing_road_eligibility(p_listing uuid, p_ngo uuid DEFAULT NULL::uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_l public.listings%rowtype; v_snapshot text; v_radius integer;
begin
  delete from public.ngo_listing_road_eligibility
   where listing_id = p_listing and (p_ngo is null or ngo_user_id = p_ngo);
  select * into v_l from public.listings where listing_id = p_listing;
  v_snapshot := public.geolock_active_road_snapshot();
  select geofence_radius_m into v_radius from public.coordination_config where singleton;
  if not found or v_snapshot is null or v_l.pickup_road_node_id is null or v_radius is null then
    return;
  end if;
  -- [C2] Never complete a refresh against an uncertified graph or radius.
  if routing_private.claim_eligibility_search_radius(v_snapshot, v_radius) is null then
    raise exception 'ELIGIBILITY_GRAPH_CERTIFICATE_MISMATCH';
  end if;

  insert into public.ngo_listing_road_eligibility(listing_id, ngo_user_id,
    network_snapshot_id, ngo_road_node_id, listing_road_node_id, road_distance_km,
    geofence_radius_m, outcome)
  with candidates as (
    select n.user_id, n.road_node_id
      from public.ngo_profiles n
     where n.active_flag and n.location_verified_at is not null
       and n.road_node_id is not null
       and (p_ngo is null or n.user_id = p_ngo)
  ), costs as materialized (
    select * from routing_private.claim_eligibility_costs(
      array(select distinct c.road_node_id::bigint from candidates c),
      array[v_l.pickup_road_node_id::bigint],
      v_l.pickup_road_node_id::bigint, v_snapshot, v_radius)
  )
  select p_listing, c.user_id, v_snapshot, c.road_node_id, v_l.pickup_road_node_id,
         k.road_km, v_radius, k.outcome
    from candidates c
    join costs k on k.source_node = c.road_node_id::bigint
   where k.outcome is not null
   order by c.user_id
  on conflict (listing_id, ngo_user_id) do update
    set network_snapshot_id = excluded.network_snapshot_id,
        ngo_road_node_id = excluded.ngo_road_node_id,
        listing_road_node_id = excluded.listing_road_node_id,
        road_distance_km = excluded.road_distance_km,
        geofence_radius_m = excluded.geofence_radius_m,
        outcome = excluded.outcome,
        computed_at = clock_timestamp();
end $$;


--
-- Name: geolock_refresh_ngo_road_eligibility(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_refresh_ngo_road_eligibility(p_ngo uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_n public.ngo_profiles%rowtype; v_snapshot text; v_radius integer;
begin
  delete from public.ngo_listing_road_eligibility e
   where e.ngo_user_id = p_ngo
     and exists (select 1 from public.listings l
                  where l.listing_id = e.listing_id
                    and (l.listing_status = 'AVAILABLE'
                         or exists (select 1 from public.donation_claims c
                                     where c.listing_id = l.listing_id and c.ngo_user_id = p_ngo
                                       and c.claim_status in ('ACTIVE','COMPLETED','RECONCILIATION_REQUIRED'))));
  select * into v_n from public.ngo_profiles where user_id = p_ngo;
  v_snapshot := public.geolock_active_road_snapshot();
  select geofence_radius_m into v_radius from public.coordination_config where singleton;
  if not found or v_snapshot is null or v_n.road_node_id is null
     or v_n.location_verified_at is null or not v_n.active_flag or v_radius is null then
    return;
  end if;
  -- [C2]
  if routing_private.claim_eligibility_search_radius(v_snapshot, v_radius) is null then
    raise exception 'ELIGIBILITY_GRAPH_CERTIFICATE_MISMATCH';
  end if;

  insert into public.ngo_listing_road_eligibility(listing_id, ngo_user_id,
    network_snapshot_id, ngo_road_node_id, listing_road_node_id, road_distance_km,
    geofence_radius_m, outcome)
  with targets as (
    select l.listing_id, l.pickup_road_node_id
      from public.listings l
     where l.pickup_road_node_id is not null
       and (l.listing_status = 'AVAILABLE'
            or exists (select 1 from public.donation_claims c
                        where c.listing_id = l.listing_id and c.ngo_user_id = p_ngo
                          and c.claim_status in ('ACTIVE','COMPLETED','RECONCILIATION_REQUIRED')))
  ), costs as materialized (
    select * from routing_private.claim_eligibility_costs(
      array[v_n.road_node_id::bigint],
      array(select distinct t.pickup_road_node_id::bigint from targets t),
      v_n.road_node_id::bigint, v_snapshot, v_radius)
  )
  select t.listing_id, p_ngo, v_snapshot, v_n.road_node_id, t.pickup_road_node_id,
         k.road_km, v_radius, k.outcome
    from targets t
    join costs k on k.target_node = t.pickup_road_node_id::bigint
   where k.outcome is not null
   order by t.listing_id
  on conflict (listing_id, ngo_user_id) do update
    set network_snapshot_id = excluded.network_snapshot_id,
        ngo_road_node_id = excluded.ngo_road_node_id,
        listing_road_node_id = excluded.listing_road_node_id,
        road_distance_km = excluded.road_distance_km,
        geofence_radius_m = excluded.geofence_radius_m,
        outcome = excluded.outcome,
        computed_at = clock_timestamp();
end $$;


--
-- Name: geolock_require_hub_open(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_require_hub_open() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_hours jsonb; v_day date;
begin
  if new.reservation_status = 'ACTIVE' then
    if not public.geolock_hub_is_verified(new.hub_id) then
      raise exception 'HUB_NOT_VERIFIED';
    end if;
    select operating_hours into v_hours from public.community_hubs where hub_id = new.hub_id;
    if not public.geolock_valid_operating_hours(v_hours) then
      raise exception 'HUB_HOURS_NOT_SET';
    end if;
    -- The booked day is the day of the closing time (a 24:00 close ends just after it).
    v_day := ((new.expires_at - interval '1 second') at time zone 'Asia/Kuala_Lumpur')::date;
    if public.geolock_hub_open_minutes(v_hours,
         greatest(clock_timestamp(), v_day::timestamp at time zone 'Asia/Kuala_Lumpur'),
         new.expires_at) < public.geolock_min_handover_minutes() then
      raise exception 'HUB_CLOSED_ON_DROPOFF_DAY';
    end if;
  end if;
  return new;
end $$;


--
-- Name: geolock_require_hub_route(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_require_hub_route() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
begin
  if new.reservation_status = 'ACTIVE' and not exists (
       select 1 from public.geolock_donation_hub_routes(new.donation_id) r
        where r.hub_id = new.hub_id) then
    raise exception 'ROUTE_UNAVAILABLE';
  end if;
  return new;
end $$;


--
-- Name: geolock_resolve_road_node(double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_resolve_road_node(p_latitude double precision, p_longitude double precision) RETURNS TABLE(node_id text, snap_distance_m double precision, snapshot_id text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
  with pt as (
    select extensions.ST_SetSRID(extensions.ST_MakePoint(p_longitude, p_latitude), 4326) as g
    where p_latitude between -90 and 90 and p_longitude between -180 and 180
  )
  select n.osm_node_id::text,
         extensions.ST_Distance(n.geog, pt.g::extensions.geography),
         n.network_snapshot_id
  from pt
  join public.road_network_coverage c
    on c.active_flag and c.dataset_kind = 'OPERATIONAL' and c.approved_at is not null
   and extensions.ST_Covers(c.coverage_area, pt.g)
  join public.road_network_nodes n
    on n.network_snapshot_id = c.network_snapshot_id and n.active_flag
   and extensions.ST_DWithin(n.geog, pt.g::extensions.geography, c.max_snap_distance_m)
  order by n.geog <-> pt.g::extensions.geography
  limit 1
$$;


--
-- Name: geolock_road_component(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_road_component(p_node text) RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $_$
  select n.component_id from public.road_network_nodes n
   where p_node ~ '^[0-9]{1,18}$' and n.osm_node_id = p_node::bigint and n.active_flag
     and n.network_snapshot_id = public.geolock_active_road_snapshot()
$_$;


--
-- Name: geolock_road_costs(bigint[], bigint[], double precision, double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_road_costs(p_sources bigint[], p_targets bigint[], p_center_lat double precision, p_center_lon double precision, p_radius_m double precision) RETURNS TABLE(source_node bigint, target_node bigint, road_km double precision)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_snapshot text := public.geolock_active_road_snapshot(); v_sql text;
begin
  if v_snapshot is null or coalesce(cardinality(p_sources), 0) = 0
     or coalesce(cardinality(p_targets), 0) = 0 then
    return;
  end if;
  v_sql := format(
    'select e.edge_id as id, e.source_node as source, e.target_node as target,
            e.road_km::float8 as cost, -1::float8 as reverse_cost
       from public.road_network_nodes n
       join public.road_network_edges e on e.source_node = n.osm_node_id
      where n.network_snapshot_id = %L and n.active_flag
        and extensions.ST_DWithin(n.geog,
              extensions.ST_SetSRID(extensions.ST_MakePoint(%L::float8, %L::float8), 4326)::extensions.geography,
              %L::float8)',
    v_snapshot, p_center_lon, p_center_lat, p_radius_m);
  return query
    select s, s, 0::float8
      from unnest(p_sources) s where s = any(p_targets)
    union all
    select c.start_vid, c.end_vid, c.agg_cost
      from extensions.pgr_dijkstraCost(v_sql, p_sources, p_targets, true) c;
  -- road_km is stored as real (float4); sums are exact to well under 1 m.
end $$;


--
-- Name: geolock_road_eligible_km(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_road_eligible_km(p_ngo uuid, p_listing uuid) RETURNS double precision
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
  select e.road_distance_km from public.ngo_listing_road_eligibility e
    join public.ngo_profiles n on n.user_id=e.ngo_user_id
    join public.listings l on l.listing_id=e.listing_id
    join public.coordination_config cfg on cfg.singleton
   where e.ngo_user_id=p_ngo and e.listing_id=p_listing and e.outcome='ELIGIBLE'
     and e.network_snapshot_id=public.geolock_active_road_snapshot()
     and routing_private.claim_eligibility_search_radius(e.network_snapshot_id,cfg.geofence_radius_m) is not null
     and e.ngo_road_node_id=n.road_node_id and e.listing_road_node_id=l.pickup_road_node_id
     and e.geofence_radius_m=cfg.geofence_radius_m
     and e.road_distance_km*1000<=cfg.geofence_radius_m
     and n.location_verified_at is not null and n.active_flag
     and public.geolock_ngo_eligibility_ready(p_ngo)
     and public.geolock_listing_eligibility_ready(p_listing)
$$;


--
-- Name: geolock_storage_can_delete_unattached_image(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_storage_can_delete_unattached_image(p_bucket text, p_name text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $_$
declare v_actor uuid:=auth.uid();
begin
  if v_actor is null or p_bucket<>'geolock-donation-images' then return false; end if;
  if p_name ~ ('^'||v_actor::text||'/pending/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}[.](jpg|jpeg|png|webp)$') then
    return exists(select 1 from public.donor_profiles dp where dp.user_id=v_actor)
      and not exists(select 1 from public.donation_images i where i.storage_path=p_name)
      and not exists(select 1 from public.hub_batch_images i where i.storage_path=p_name);
  end if;
  if p_name ~ ('^'||v_actor::text||'/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}[.](jpg|jpeg|png|webp)$') then
    return exists(select 1 from public.donor_profiles dp where dp.user_id=v_actor)
      and exists(select 1 from public.donations d
        where d.donation_id::text=split_part(p_name,'/',2) and d.donor_user_id=v_actor)
      and not exists(select 1 from public.donation_images i where i.storage_path=p_name)
      and not exists(select 1 from public.hub_batch_images i where i.storage_path=p_name);
  end if;
  if p_name ~ ('^'||v_actor::text||'/batches/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}[.](jpg|jpeg|png|webp)$') then
    return exists(select 1 from public.hub_batches b
        join public.community_hubs h using(hub_id)
        where b.batch_id::text=split_part(p_name,'/',3) and h.admin_user_id=v_actor)
      and not exists(select 1 from public.donation_images i where i.storage_path=p_name)
      and not exists(select 1 from public.hub_batch_images i where i.storage_path=p_name);
  end if;
  return false;
end;
$_$;


--
-- Name: geolock_storage_can_read_image(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_storage_can_read_image(p_bucket text, p_name text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $_$
declare v_actor uuid:=auth.uid();
begin
  if v_actor is null or p_bucket<>'geolock-donation-images' then return false; end if;
  if p_name ~ ('^'||v_actor::text||'/pending/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}[.](jpg|jpeg|png|webp)$') then
    if exists(select 1 from public.donor_profiles dp where dp.user_id=v_actor) then
      return true;
    end if;
    -- Once attached, the same pending-path object can also be read by a
    -- permitted NGO claimant or hub admin through the existing role helper.
  end if;
  return public.can_read_geolock_donation_image(p_name)
    or public.can_read_geolock_batch_image(p_name);
end;
$_$;


--
-- Name: geolock_storage_can_upload_batch_image(text, text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_storage_can_upload_batch_image(p_bucket text, p_name text, p_metadata jsonb) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $_$
declare
  v_actor uuid:=auth.uid();
  v_ext text:=lower(split_part(coalesce(p_name,''),'.',array_length(string_to_array(coalesce(p_name,''),'.'),1)));
  v_type text:=p_metadata->>'mimetype';
begin
  if v_actor is null or p_bucket<>'geolock-donation-images'
     or coalesce(v_type,'') not in ('image/jpeg','image/png','image/webp')
     or not exists(select 1 from storage.buckets b where b.id=p_bucket and not b.public
       and b.file_size_limit=5242880
       and b.allowed_mime_types=array['image/jpeg','image/png','image/webp']::text[])
     or (v_ext in ('jpg','jpeg') and v_type<>'image/jpeg')
     or (v_ext='png' and v_type<>'image/png')
     or (v_ext='webp' and v_type<>'image/webp')
     or v_ext not in ('jpg','jpeg','png','webp')
     or p_name !~ ('^'||v_actor::text||'/batches/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}[.](jpg|jpeg|png|webp)$') then
    return false;
  end if;
  return exists(select 1 from public.hub_batches b
    join public.community_hubs h using(hub_id)
    where b.batch_id::text=split_part(p_name,'/',3) and h.admin_user_id=v_actor)
    and not exists(select 1 from public.hub_batch_images i
      where i.batch_id::text=split_part(p_name,'/',3));
end;
$_$;


--
-- Name: geolock_storage_can_upload_donation_image(text, text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_storage_can_upload_donation_image(p_bucket text, p_name text, p_metadata jsonb) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $_$
declare
  v_actor uuid:=auth.uid();
  v_ext text:=lower(split_part(coalesce(p_name,''),'.',array_length(string_to_array(coalesce(p_name,''),'.'),1)));
  v_type text:=p_metadata->>'mimetype';
begin
  if v_actor is null or p_bucket<>'geolock-donation-images'
     or coalesce(v_type,'') not in ('image/jpeg','image/png','image/webp')
     or not exists(select 1 from storage.buckets b where b.id=p_bucket and not b.public
       and b.file_size_limit=5242880
       and b.allowed_mime_types=array['image/jpeg','image/png','image/webp']::text[])
     or (v_ext in ('jpg','jpeg') and v_type<>'image/jpeg')
     or (v_ext='png' and v_type<>'image/png')
     or (v_ext='webp' and v_type<>'image/webp')
     or v_ext not in ('jpg','jpeg','png','webp')
     or not exists(select 1 from public.donor_profiles dp where dp.user_id=v_actor) then
    return false;
  end if;
  -- Storage's pre-insert RLS probe supplies mimetype and contentLength; it does
  -- not reliably supply the final size key yet. The private bucket enforces the
  -- 5 MB transfer limit, and the create RPC checks stored metadata.size before
  -- attaching the object.
  if p_name ~ ('^'||v_actor::text||'/pending/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}[.](jpg|jpeg|png|webp)$') then
    return true;
  end if;
  -- Legacy path remains supported for an existing donor-owned donation.
  if p_name ~ ('^'||v_actor::text||'/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}[.](jpg|jpeg|png|webp)$') then
    return exists(select 1 from public.donations d
      where d.donation_id::text=split_part(p_name,'/',2) and d.donor_user_id=v_actor);
  end if;
  return false;
end;
$_$;


--
-- Name: geolock_transition_listing_donations(uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_transition_listing_donations(p_listing uuid, p_from text, p_to text) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
 -- Compatibility for unreviewed/future callers: no guessed claim, lease or request IDs.
 PERFORM public.geolock_transition_listing_donations(p_listing,p_from,p_to,NULL,NULL,'STATE_TRANSITION_ACCEPTED');
END $$;


--
-- Name: geolock_transition_listing_donations(uuid, text, text, uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_transition_listing_donations(p_listing uuid, p_from text, p_to text, p_claim uuid, p_request uuid, p_reason text) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_l public.listings%rowtype; v_id uuid; v_claim uuid; v_lease uuid; v_request uuid; v_correlation uuid:=coalesce(p_request,gen_random_uuid());
begin
  if not public.geolock_lock_listing_donations(p_listing,array[p_from]) then
    raise exception 'LISTING_DONATION_SET_STATE_MISMATCH';
  end if;
  select * into v_l from public.listings where listing_id=p_listing;
  -- Explicit context comes only from protected callers, never "latest historical claim".
  if p_claim is not null then
    select c.claim_id,le.lease_id into strict v_claim,v_lease
    from public.donation_claims c join public.claim_leases le using(claim_id)
    where c.claim_id=p_claim and c.listing_id=p_listing;
  elsif p_request is not null then
    raise exception 'AUDIT_REQUEST_WITHOUT_CLAIM_CONTEXT';
  end if;
  if p_reason is null then raise exception 'AUDIT_REASON_REQUIRED'; end if;
  v_request:=p_request; -- NULL when the caller API has no operation request ID.

  for v_id in
    select d.donation_id from public.donations d
    where (v_l.source_type='DIRECT_DONATION' and d.donation_id=v_l.donation_id)
      or (v_l.source_type='HUB_BATCH' and exists(select 1 from public.hub_batch_members m
        where m.batch_id=v_l.batch_id and m.donation_id=d.donation_id and m.membership_status='ACTIVE'))
    order by d.donation_id
  loop
    update public.donations set donation_status=p_to where donation_id=v_id and donation_status=p_from;
    if not found then raise exception 'LISTING_DONATION_SET_CHANGED'; end if;
    insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
      claim_id,lease_id,previous_state,requested_state,resulting_state,outcome,details,
      request_id,correlation_id,reason_code,software_version,configuration_version)
    values(auth.uid(),case when auth.uid() is null then 'SYSTEM'
      else (select role from public.user_profiles where user_id=auth.uid()) end,
      'DONATION',v_id,'DONATION_STATUS_CHANGED',v_claim,v_lease,p_from,p_to,p_to,'SUCCESS',
      jsonb_build_object('listing_id',p_listing,'donation_id',v_id,
        'ngo_id',(select ngo_user_id from public.donation_claims where claim_id=v_claim),
        'transaction_id',pg_current_xact_id()::text,'claim_context_available',p_claim is not null),v_request,v_correlation,
      p_reason,
      'geolock-claim-audit-v1',(select config_version from public.coordination_config where singleton));
  end loop;
end;
$$;


--
-- Name: geolock_valid_operating_hours(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_valid_operating_hours(p_hours jsonb) RETURNS boolean
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $_$
declare v_day text; v_list jsonb; v_iv jsonb; v_prev time; v_open time; v_close time; v_count integer := 0;
begin
  if p_hours is null or jsonb_typeof(p_hours) <> 'object' then return false; end if;
  for v_day, v_list in select key, value from jsonb_each(p_hours) loop
    if v_day not in ('mon','tue','wed','thu','fri','sat','sun') or jsonb_typeof(v_list) <> 'array' then
      return false;
    end if;
    v_prev := null;
    for v_iv in select value from jsonb_array_elements(v_list)
                order by value->>'open' loop
      if jsonb_typeof(v_iv) <> 'object'
         or coalesce(v_iv->>'open', '') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
         or coalesce(v_iv->>'close', '') !~ '^(([01][0-9]|2[0-3]):[0-5][0-9]|24:00)$' then
        return false;
      end if;
      v_open := (v_iv->>'open')::time;
      v_close := case when v_iv->>'close' = '24:00' then null else (v_iv->>'close')::time end;
      if v_close is not null and v_close <= v_open then return false; end if;
      if v_prev is not null and v_open < v_prev then return false; end if;
      v_prev := coalesce(v_close, '23:59:59.999999'::time);
      v_count := v_count + 1;
    end loop;
  end loop;
  return v_count > 0;
end $_$;


--
-- Name: geolock_validate_donation_at_commit(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.geolock_validate_donation_at_commit() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  perform public.geolock_assert_donation_lifecycle(new.donation_id);
  return null;
end;
$$;


--
-- Name: get_active_donation_categories(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_active_donation_categories() RETURNS TABLE(category_id uuid, category_name text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then
    raise exception 'UNAUTHENTICATED';
  end if;
  if not exists (
    select 1 from public.user_profiles p where p.user_id = auth.uid()
  ) then
    raise exception 'PROFILE_REQUIRED';
  end if;

  return query
  select c.category_id, c.category_name
  from public.donation_categories c
  where c.active_flag
  order by c.category_name;
end;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: audit_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_events (
    event_id uuid DEFAULT gen_random_uuid() NOT NULL,
    actor_user_id uuid,
    actor_role text,
    entity_type text NOT NULL,
    entity_id uuid,
    event_type text NOT NULL,
    request_id uuid,
    claim_id uuid,
    lease_id uuid,
    correlation_id uuid,
    previous_state text,
    requested_state text,
    resulting_state text,
    reason_code text,
    outcome text NOT NULL,
    details jsonb DEFAULT '{}'::jsonb NOT NULL,
    software_version text,
    configuration_version text,
    occurred_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT audit_events_outcome_check CHECK ((outcome = ANY (ARRAY['SUCCESS'::text, 'REJECTED'::text, 'ERROR'::text])))
);


--
-- Name: get_authorized_audit_events(text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_authorized_audit_events(p_entity_type text, p_entity_id uuid) RETURNS SETOF public.audit_events
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $_$
declare v_user uuid:=auth.uid(); v_role text; v_allowed boolean:=false;
begin
  if v_user is null then raise exception 'UNAUTHENTICATED'; end if;
  select p.role into v_role from public.user_profiles p where p.user_id=v_user;
  if v_role='DONOR' then
    v_allowed:=exists(select 1 from public.donations d where d.donor_user_id=v_user
      and (d.donation_id=p_entity_id or exists(select 1 from public.listings l
      where l.donation_id=d.donation_id and l.listing_id=p_entity_id)));
  elsif v_role='NGO' then
    v_allowed:=exists(select 1 from public.donation_claims c join public.listings l using(listing_id)
      where c.ngo_user_id=v_user and (c.claim_id=p_entity_id or l.listing_id=p_entity_id or l.donation_id=p_entity_id or (l.source_type='HUB_BATCH' and exists(
        select 1 from public.hub_batch_members bm where bm.batch_id=l.batch_id and bm.donation_id=p_entity_id))))
      or exists(select 1 from public.claim_requests q where q.ngo_user_id=v_user and q.listing_id=p_entity_id)
      or exists(select 1 from public.operation_failure_events f where f.operation_name='claim_listing'
        and f.details->>'rollback_confirmed'='true' and f.details->>'software_version'='geolock-claim-audit-v1'
        and f.actor_user_id=v_user and (f.listing_id=p_entity_id or f.donation_id=p_entity_id
          or f.details->'donation_ids' @> jsonb_build_array(p_entity_id)));
  elsif v_role='HUB_ADMIN' then
    v_allowed:=exists(select 1 from public.community_hubs h where h.admin_user_id=v_user
      and (h.hub_id=p_entity_id or exists(select 1 from public.hub_reservations r
      where r.hub_id=h.hub_id and r.donation_id=p_entity_id) or exists(select 1 from public.hub_inventory i
      where i.hub_id=h.hub_id and i.donation_id=p_entity_id)));
  end if;
  if not v_allowed then raise exception 'AUDIT_NOT_FOUND_OR_FORBIDDEN'; end if;
  return query select events.* from (select a.* from public.audit_events a
    where (a.entity_id=p_entity_id or a.details->>'donation_id'=p_entity_id::text
      or a.details->>'listing_id'=p_entity_id::text or a.claim_id=p_entity_id
      or a.details->'donation_ids' @> jsonb_build_array(p_entity_id))
      and (v_role<>'NGO' or (a.event_type<>'DONOR_PRIVATE_DATA' and
       (a.actor_user_id=v_user or exists(select 1 from public.donation_claims own
         where own.claim_id=a.claim_id and own.ngo_user_id=v_user))))

  -- Read-only projection of confirmed rollback evidence; historical rows stay in their original ledger.
  -- NGO access is actor-scoped; no claim ownership is inferred from a failed request.
  union all select (jsonb_populate_record(null::public.audit_events,jsonb_build_object(
    'event_id',f.failure_id,'actor_user_id',f.actor_user_id,'actor_role',f.actor_role,
    'entity_type','LISTING','entity_id',f.listing_id,'event_type','CLAIM_FAILURE',
    'request_id',f.request_id,'claim_id',f.claim_id,'lease_id',null,
    'correlation_id',case when f.details->>'correlation_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      then f.details->>'correlation_id' else null end,
    'previous_state',f.details->>'previous_state','requested_state',f.details->>'requested_state',
    'resulting_state',f.details->>'resulting_state','reason_code',f.reason_code,'outcome','ERROR',
    'details',f.details||jsonb_build_object('audit_source','operation_failure_events',
      'donation_id',f.donation_id,'listing_id',f.listing_id,'ngo_id',f.actor_user_id),
    'software_version',f.details->>'software_version','configuration_version',f.details->>'configuration_version',
    'occurred_at',f.occurred_at))).*
  from public.operation_failure_events f where f.operation_name='claim_listing'
   and f.details->>'rollback_confirmed'='true' and f.details->>'software_version'='geolock-claim-audit-v1'
   and (f.listing_id=p_entity_id or f.donation_id=p_entity_id or f.claim_id=p_entity_id
     or f.details->'donation_ids' @> jsonb_build_array(p_entity_id))
   and (v_role<>'NGO' or f.actor_user_id=v_user)
  ) events order by events.occurred_at,events.event_id;
end;
$_$;


--
-- Name: get_batch_images(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_batch_images(p_batch uuid) RETURNS TABLE(image_id uuid, storage_path text, is_cover boolean, content_type text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  return query select i.image_id,i.storage_path,i.is_primary,i.content_type
    from public.hub_batch_images i
   where i.batch_id=p_batch
     and public.can_read_geolock_batch_image(i.storage_path)
   order by i.created_at,i.image_id;
end;
$$;


--
-- Name: get_claimed_listing_constituents(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_claimed_listing_constituents(p_claim uuid) RETURNS TABLE(donation_id uuid, title text, total_weight_kg numeric, donation_status text, primary_image_path text, batch_cover_path text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_listing public.listings%rowtype;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select l.* into v_listing from public.donation_claims c
  join public.listings l using(listing_id)
  where c.claim_id=p_claim and c.ngo_user_id=auth.uid()
    and (c.claim_status in ('COMPLETED','RECONCILIATION_REQUIRED')
      or (c.claim_status='ACTIVE' and exists(select 1 from public.claim_leases le
          where le.claim_id=c.claim_id and le.lease_status='ACTIVE'
            and le.expires_at>clock_timestamp())));
  if not found then raise exception 'CLAIM_NOT_FOUND_OR_FORBIDDEN'; end if;
  return query
  select d.donation_id,d.title,d.total_weight_kg,d.donation_status,di.storage_path,bi.storage_path
  from public.donations d
  left join lateral(select i.storage_path from public.donation_images i
    where i.donation_id=d.donation_id and i.display_order=1 limit 1) di on true
  left join lateral(select i.storage_path from public.hub_batch_images i
    where i.batch_id=v_listing.batch_id and i.is_primary limit 1) bi on true
  where (v_listing.source_type='DIRECT_DONATION' and d.donation_id=v_listing.donation_id)
     or (v_listing.source_type='HUB_BATCH' and exists(
       select 1 from public.hub_batch_members m where m.batch_id=v_listing.batch_id
         and m.donation_id=d.donation_id and m.membership_status='ACTIVE'))
  order by d.created_at,d.donation_id;
end;
$$;


--
-- Name: get_claimed_listing_constituents_v2(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_claimed_listing_constituents_v2(p_claim uuid) RETURNS TABLE(donation_id uuid, title text, total_weight_kg numeric, donation_status text, primary_image_path text, batch_cover_path text, donation_description text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_listing public.listings%rowtype;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select l.* into v_listing from public.donation_claims c
  join public.listings l using(listing_id)
  where c.claim_id=p_claim and c.ngo_user_id=auth.uid()
    and (c.claim_status in ('COMPLETED','RECONCILIATION_REQUIRED')
      or (c.claim_status='ACTIVE' and exists(select 1 from public.claim_leases le
          where le.claim_id=c.claim_id and le.lease_status='ACTIVE'
            and le.expires_at>clock_timestamp())));
  if not found then raise exception 'CLAIM_NOT_FOUND_OR_FORBIDDEN'; end if;
  return query
  -- Keep the legacy constituent scope. Description has its own active-claim gate.
  with description_access as materialized (
    select exists (
      select 1 from public.donation_claims c
      join public.claim_leases le using (claim_id)
      join public.listings l using (listing_id)
      join public.ngo_profiles n on n.user_id = c.ngo_user_id
      where c.claim_id = p_claim and c.ngo_user_id = auth.uid() and n.active_flag
        and c.claim_status = 'ACTIVE' and le.lease_status = 'ACTIVE'
        and le.expires_at > clock_timestamp()
        and l.listing_id = v_listing.listing_id and l.listing_status = 'CLAIMED'
        and (l.listing_expires_at is null or l.listing_expires_at > clock_timestamp())
    ) as allowed
  )
  select d.donation_id,d.title,d.total_weight_kg,d.donation_status,di.storage_path,bi.storage_path,
    case when description_access.allowed and d.description ~ '[^[:space:]]' then d.description end
  from public.donations d
  cross join description_access
  left join lateral(select i.storage_path from public.donation_images i
    where i.donation_id=d.donation_id and i.display_order=1 limit 1) di on true
  left join lateral(select i.storage_path from public.hub_batch_images i
    where i.batch_id=v_listing.batch_id and i.is_primary limit 1) bi on true
  where (v_listing.source_type='DIRECT_DONATION' and d.donation_id=v_listing.donation_id)
     or (v_listing.source_type='HUB_BATCH' and exists(
       select 1 from public.hub_batch_members m where m.batch_id=v_listing.batch_id
         and m.donation_id=d.donation_id and m.membership_status='ACTIVE'))
  order by d.created_at,d.donation_id;
end;
$$;


--
-- Name: get_claimed_listing_detail(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_claimed_listing_detail(p_claim uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE v jsonb; BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
 SELECT jsonb_build_object('claim_id',c.claim_id,'claim_status',c.claim_status,
  'listing_id',l.listing_id,'listing_status',l.listing_status,'source_type',l.source_type,
  'pickup_address',CASE WHEN routing_private.coord_location_allowed(c.claim_id) THEN CASE WHEN l.source_type='DIRECT_DONATION' THEN d.pickup_address ELSE h.address_text END ELSE NULL END,
  'latitude',CASE WHEN routing_private.coord_location_allowed(c.claim_id) THEN l.pickup_latitude ELSE NULL END,
  'longitude',CASE WHEN routing_private.coord_location_allowed(c.claim_id) THEN l.pickup_longitude ELSE NULL END,
  'listing_weight_kg',l.listing_weight_kg,'lease_status',le.lease_status,'lease_expires_at',le.expires_at,
  'donation_ids',coalesce((SELECT jsonb_agg(m.donation_id) FROM public.hub_batch_members m WHERE m.batch_id=l.batch_id AND m.membership_status='ACTIVE'),
   CASE WHEN d.donation_id IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(d.donation_id) END)) INTO v
 FROM public.donation_claims c JOIN public.listings l USING(listing_id)
 LEFT JOIN public.donations d ON d.donation_id=l.donation_id LEFT JOIN public.hub_batches b ON b.batch_id=l.batch_id
 LEFT JOIN public.community_hubs h ON h.hub_id=b.hub_id LEFT JOIN public.claim_leases le USING(claim_id)
 WHERE c.claim_id=p_claim AND c.ngo_user_id=auth.uid();
 IF v IS NULL THEN RAISE EXCEPTION 'CLAIM_NOT_FOUND_OR_FORBIDDEN'; END IF; RETURN v;
END $$;


--
-- Name: get_claimed_listing_items(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_claimed_listing_items(p_claim uuid) RETURNS TABLE(donation_id uuid, item_id uuid, item_position smallint, item_name text, category_name text, quantity integer, unit_label text, unit_weight_kg numeric, item_condition text, photo_image_id uuid, photo_path text, photo_content_type text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
#variable_conflict use_column
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  return query
  with allowed as materialized (
    select distinct c.donation_id from public.get_claimed_listing_constituents_v2(p_claim) c
  )
  select i.donation_id, i.item_id, i.item_position, i.item_name, cat.category_name, i.quantity,
         i.unit_label, i.unit_weight_kg, i.item_condition, img.image_id,
         case when public.can_read_geolock_donation_image(img.storage_path) then img.storage_path end,
         case when public.can_read_geolock_donation_image(img.storage_path) then img.content_type end
  from allowed a
  join public.donation_items i on i.donation_id = a.donation_id
  join public.donation_categories cat on cat.category_id = i.category_id
  left join public.donation_images img on img.item_id = i.item_id
  order by i.donation_id, i.item_position nulls last, i.created_at, i.item_id;
end;
$$;


--
-- Name: get_donation_images(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_donation_images(p_donation uuid) RETURNS TABLE(image_id uuid, storage_path text, display_order smallint, is_cover boolean, content_type text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  return query select i.image_id,i.storage_path,i.display_order,i.display_order=1,i.content_type
    from public.donation_images i
   where i.donation_id=p_donation
     and public.can_read_geolock_donation_image(i.storage_path)
   order by i.display_order;
end;
$$;


--
-- Name: get_eligible_listing_constituents(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_eligible_listing_constituents(p_listing uuid) RETURNS TABLE(donation_id uuid, title text, total_weight_kg numeric, donation_status text, primary_image_path text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    AS $$
declare v_ngo public.ngo_profiles%rowtype; v_listing public.listings%rowtype;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select * into v_ngo from public.ngo_profiles where user_id=auth.uid() and active_flag;
  if not found or v_ngo.location_verified_at is null then raise exception 'VERIFIED_NGO_ONLY'; end if;
  select l.* into v_listing from public.listings l
   where l.listing_id=p_listing and l.listing_status='AVAILABLE'
     and (l.listing_expires_at is null or l.listing_expires_at>clock_timestamp())
     and public.geolock_road_eligible_km(v_ngo.user_id,l.listing_id) is not null
     and ((l.source_type='DIRECT_DONATION' and exists(select 1 from public.donations d
       where d.donation_id=l.donation_id and d.donation_status='AVAILABLE'))
       or (l.source_type='HUB_BATCH' and exists(select 1 from public.hub_batches b
         where b.batch_id=l.batch_id and b.batch_status='PUBLISHED')));
  if not found then raise exception 'LISTING_NOT_ELIGIBLE'; end if;
  return query
  select d.donation_id,d.title,d.total_weight_kg,d.donation_status,
    case when public.can_read_geolock_donation_image(i.storage_path) then i.storage_path end
  from public.donations d
  left join lateral(select x.storage_path from public.donation_images x
    where x.donation_id=d.donation_id and x.display_order=1 limit 1) i on true
  where (v_listing.source_type='DIRECT_DONATION' and d.donation_id=v_listing.donation_id)
     or (v_listing.source_type='HUB_BATCH' and exists(select 1 from public.hub_batch_members m
       where m.batch_id=v_listing.batch_id and m.donation_id=d.donation_id
         and m.membership_status='ACTIVE'))
  order by d.created_at,d.donation_id;
end;
$$;


--
-- Name: get_eligible_listing_constituents_v2(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_eligible_listing_constituents_v2(p_listing uuid) RETURNS TABLE(donation_id uuid, title text, total_weight_kg numeric, donation_status text, primary_image_path text, donation_description text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    AS $$
declare v_ngo public.ngo_profiles%rowtype; v_listing public.listings%rowtype;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select * into v_ngo from public.ngo_profiles where user_id=auth.uid() and active_flag;
  if not found or v_ngo.location_verified_at is null then raise exception 'VERIFIED_NGO_ONLY'; end if;
  select l.* into v_listing from public.listings l
   where l.listing_id=p_listing and l.listing_status='AVAILABLE'
     and (l.listing_expires_at is null or l.listing_expires_at>clock_timestamp())
     and public.geolock_road_eligible_km(v_ngo.user_id,l.listing_id) is not null
     and ((l.source_type='DIRECT_DONATION' and exists(select 1 from public.donations d
       where d.donation_id=l.donation_id and d.donation_status='AVAILABLE'))
       or (l.source_type='HUB_BATCH' and exists(select 1 from public.hub_batches b
         where b.batch_id=l.batch_id and b.batch_status='PUBLISHED')));
  if not found then raise exception 'LISTING_NOT_ELIGIBLE'; end if;
  return query
  select d.donation_id,d.title,d.total_weight_kg,d.donation_status,
    case when public.can_read_geolock_donation_image(i.storage_path) then i.storage_path end,
    case when d.description ~ '[^[:space:]]' then d.description end
  from public.donations d
  left join lateral(select x.storage_path from public.donation_images x
    where x.donation_id=d.donation_id and x.display_order=1 limit 1) i on true
  join public.listings l on l.listing_id = p_listing
  join public.ngo_profiles n on n.user_id = auth.uid()
  where n.active_flag and n.location_verified_at is not null
    and l.listing_status = 'AVAILABLE'
    and (l.listing_expires_at is null or l.listing_expires_at > clock_timestamp())
    and public.geolock_road_eligible_km(n.user_id, l.listing_id) is not null
    and (
      (l.source_type = 'DIRECT_DONATION' and d.donation_id = l.donation_id
        and d.donation_status = 'AVAILABLE')
      or (l.source_type = 'HUB_BATCH' and exists (
        select 1 from public.hub_batches b
        join public.hub_batch_members m on m.batch_id = b.batch_id
        where b.batch_id = l.batch_id and b.batch_status = 'PUBLISHED'
          and m.donation_id = d.donation_id and m.membership_status = 'ACTIVE'
      ))
    )
  order by d.created_at,d.donation_id;
end;
$$;


--
-- Name: get_eligible_listing_items(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_eligible_listing_items(p_listing uuid) RETURNS TABLE(donation_id uuid, item_id uuid, item_position smallint, item_name text, category_name text, quantity integer, unit_label text, unit_weight_kg numeric, item_condition text, photo_image_id uuid, photo_path text, photo_content_type text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
#variable_conflict use_column
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  return query
  with allowed as materialized (
    select distinct c.donation_id from public.get_eligible_listing_constituents_v2(p_listing) c
  )
  select i.donation_id, i.item_id, i.item_position, i.item_name, cat.category_name, i.quantity,
         i.unit_label, i.unit_weight_kg, i.item_condition, img.image_id,
         case when public.can_read_geolock_donation_image(img.storage_path) then img.storage_path end,
         case when public.can_read_geolock_donation_image(img.storage_path) then img.content_type end
  from allowed a
  join public.donation_items i on i.donation_id = a.donation_id
  join public.donation_categories cat on cat.category_id = i.category_id
  left join public.donation_images img on img.item_id = i.item_id
  order by i.donation_id, i.item_position nulls last, i.created_at, i.item_id;
end;
$$;


--
-- Name: get_hub_batch_details(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_hub_batch_details(p_hub uuid, p_batch uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_result jsonb;
begin
  if auth.uid() is null or not exists(select 1 from public.community_hubs
    where hub_id=p_hub and admin_user_id=auth.uid()) then raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN'; end if;
  select jsonb_build_object(
    'batch_id',b.batch_id,'batch_status',b.batch_status,'batch_weight_kg',b.batch_weight_kg,
    'batch_cover_path',coalesce(bi.storage_path,member_img.storage_path),
    'donations',coalesce((select jsonb_agg(jsonb_build_object(
      'donation_id',d.donation_id,'title',d.title,'weight_kg',d.total_weight_kg,
      'donation_status',d.donation_status,'primary_image_path',di.storage_path)
      order by d.created_at,d.donation_id)
      from public.hub_batch_members m join public.donations d using(donation_id)
      left join lateral(select i.storage_path from public.donation_images i
        where i.donation_id=d.donation_id and i.display_order=1 limit 1) di on true
      where m.batch_id=b.batch_id and m.membership_status='ACTIVE'),'[]'::jsonb)
  ) into v_result
  from public.hub_batches b
  left join lateral(select i.storage_path from public.hub_batch_images i
    where i.batch_id=b.batch_id and i.is_primary limit 1) bi on true
  left join lateral(select i.storage_path from public.hub_batch_members m
    join public.donations d using(donation_id)
    join public.donation_images i on i.donation_id=d.donation_id and i.display_order=1
    where m.batch_id=b.batch_id and m.membership_status='ACTIVE'
    order by d.created_at,d.donation_id limit 1) member_img on true
  where b.hub_id=p_hub and b.batch_id=p_batch;
  if v_result is null then raise exception 'BATCH_NOT_FOUND_OR_FORBIDDEN'; end if;
  return v_result;
end;
$$;


--
-- Name: get_hub_dashboard(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_hub_dashboard(p_hub uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare
  v_hub public.community_hubs%rowtype;
  v_stored numeric;
  v_reserved numeric;
  v_awaiting bigint;
  v_stored_count bigint;
  v_published bigint;
  v_collections bigint;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select h.* into v_hub from public.community_hubs h
  where h.hub_id=p_hub and h.admin_user_id=auth.uid();
  if not found then raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN'; end if;

  select coalesce(sum(hr.received_weight_kg),0) into v_stored
  from public.hub_inventory hi
  join public.hub_receipts hr using(donation_id)
  where hi.hub_id=p_hub
    and hi.inventory_status in ('STORED','BATCHED','RECONCILIATION_REQUIRED');
  select coalesce(sum(r.reserved_weight_kg),0),
    count(*) filter(where r.reservation_status='ACTIVE'
      and r.expires_at>statement_timestamp()
      and not exists(select 1 from public.hub_receipts hr where hr.reservation_id=r.reservation_id))
  into v_reserved,v_awaiting
  from public.hub_reservations r
  where r.hub_id=p_hub and r.reservation_status='ACTIVE'
    and r.expires_at>statement_timestamp()
    and not exists(select 1 from public.hub_receipts hr where hr.reservation_id=r.reservation_id);
  select count(*) into v_stored_count from public.hub_inventory hi
  where hi.hub_id=p_hub and hi.inventory_status in ('STORED','BATCHED','RECONCILIATION_REQUIRED');
  select count(*) into v_published from public.hub_batches b
  where b.hub_id=p_hub and b.batch_status='PUBLISHED';
  select count(distinct pt.task_id) into v_collections
  from public.pickup_tasks pt
  join public.listings l using(listing_id)
  join public.hub_batches b on b.batch_id=l.batch_id
  where b.hub_id=p_hub and b.batch_status in ('PUBLISHED','CLAIMED')
    and pt.task_status in ('CONFIRMED','PLANNED','DISPATCHED');

  return jsonb_build_object(
    'hub_id',v_hub.hub_id,'hub_name',v_hub.hub_name,
    'capacity_kg',v_hub.capacity_kg,
    'committed_capacity_kg',v_stored+v_reserved,
    'available_capacity_kg',greatest(0,v_hub.capacity_kg-v_stored-v_reserved),
    'awaiting_dropoff_count',v_awaiting,
    'stored_donation_count',v_stored_count,
    'published_batch_count',v_published,
    'upcoming_collection_count',v_collections
  );
end;
$$;


--
-- Name: get_hub_donation_covers(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_hub_donation_covers(p_hub uuid) RETURNS TABLE(donation_id uuid, primary_image_path text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or not exists(select 1 from public.community_hubs h
    where h.hub_id=p_hub and h.admin_user_id=auth.uid()) then
    raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN';
  end if;
  return query select distinct d.donation_id,i.storage_path
  from public.donations d
  join public.donation_images i on i.donation_id=d.donation_id and i.display_order=1
  where exists(select 1 from public.hub_reservations r where r.donation_id=d.donation_id and r.hub_id=p_hub
                 and r.reservation_status='ACTIVE' and r.expires_at>clock_timestamp())
     or exists(select 1 from public.hub_inventory hi where hi.donation_id=d.donation_id and hi.hub_id=p_hub);
end;
$$;


--
-- Name: get_hub_options(uuid, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_hub_options(p_donation uuid, p_dropoff_date date DEFAULT NULL::date) RETURNS TABLE(hub_id uuid, hub_name text, address_text text, latitude double precision, longitude double precision, capacity_kg numeric, available_capacity_kg numeric, road_km double precision, operating_hours jsonb, dropoff_date date, open_minutes_on_day numeric, closes_at timestamp with time zone, utilisation_ratio numeric, capacity_pressure numeric, feasible boolean, reasons text[])
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare
  v_today date := (statement_timestamp() at time zone 'Asia/Kuala_Lumpur')::date;
  v_day date := coalesce(p_dropoff_date, (statement_timestamp() at time zone 'Asia/Kuala_Lumpur')::date);
begin
  perform public.geolock_assert_donor_hub_choice(p_donation);
  if v_day < v_today or v_day > v_today + 6 then raise exception 'DROPOFF_DATE_OUT_OF_RANGE'; end if;
  -- The AI hub-ranking API ranks only the rows with feasible = true.
  return query
  select c.hub_id, c.hub_name, c.address_text, c.latitude, c.longitude, c.capacity_kg,
    c.available_capacity_kg, c.road_km, c.operating_hours, v_day, c.open_minutes_on_day,
    c.closes_at, c.utilisation_ratio, c.capacity_pressure, c.feasible, c.reasons
  from public.geolock_hub_candidates(p_donation, statement_timestamp(), v_day) c
  order by c.feasible desc, c.road_km nulls last, c.hub_name;
end $$;


--
-- Name: get_my_authorized_route(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_authorized_route(p_route uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE v jsonb; kind text; open boolean; BEGIN
 -- Phase 2: the deployed read is unchanged; detachment/projection fields are
 -- appended by routing_private.route_view_phase2 after it.
 v:=public.get_my_authorized_route_pre_coordination(p_route); kind:=routing_private.coord_route_kind(p_route); open:=coalesce((v->>'authorization_confirmed')::boolean,false);
 v:=v||jsonb_build_object('can_cancel',open AND routing_private.coord_can_cancel(p_route),
 'no_collection_cancellation_eligible',open AND routing_private.can_cancel_released_unstarted(p_route),
 'can_close',open AND routing_private.has_recorded_pickup(p_route) AND kind IS NOT NULL,
 'closure_outcome',CASE WHEN kind IN('MIXED_OUTCOME','NO_COLLECTION') AND routing_private.has_recorded_pickup(p_route) THEN 'ABANDONED' WHEN kind='COLLECTED' THEN 'COMPLETED' ELSE NULL END,
 'collected_pickup_count',(SELECT count(*) FROM routing_private.items WHERE route_id=p_route AND collected_at IS NOT NULL),
 'resolved_uncollected_count',(SELECT count(*) FROM routing_private.deferred_stops WHERE route_id=p_route AND status='RESOLVED_UNCOLLECTED'),
 'closure_kind',coalesce((SELECT m.result->>'outcome' FROM routing_private.mixed_route_closures m WHERE m.route_id=p_route),kind),
 'vehicle_checkpoint_required',open AND routing_private.coord_checkpoint_required(p_route),
 'can_confirm_depot_checkpoint',open AND routing_private.coord_checkpoint_required(p_route) AND NOT EXISTS(SELECT 1 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) WHERE i.route_id=p_route AND t.task_status='DISPATCHED'),
 'cancellation_outcome',(SELECT a.details->>'cancellation_outcome' FROM public.audit_events a WHERE a.entity_id=p_route AND a.entity_type='ROUTE' AND a.event_type='CANCEL_UNSTARTED_ROUTE' AND a.outcome='SUCCESS' ORDER BY occurred_at DESC LIMIT 1));
 RETURN routing_private.route_view_phase2(p_route,v);
END $$;


--
-- Name: get_my_authorized_route_pre_coordination(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_authorized_route_pre_coordination(p_route uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE v jsonb; ngo uuid:=auth.uid(); next_id uuid; ok boolean:=false; blocked text; stops jsonb; mixed_ready boolean:=false;
BEGIN
 v:=public.get_my_authorized_route_pre_deferral(p_route);
 IF v->>'ngo_id' IS DISTINCT FROM ngo::text OR v->>'route_id' IS DISTINCT FROM p_route::text THEN RAISE EXCEPTION 'OWNED_MANAGED_ROUTE_NOT_FOUND'; END IF;
 SELECT x.task_id INTO next_id FROM routing_private.items x JOIN public.pickup_tasks t USING(task_id)
 WHERE x.route_id=p_route AND x.collected_at IS NULL AND x.released_at IS NULL
  AND t.task_status<>'DISPATCHED' AND NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=x.route_id AND d.task_id=x.task_id AND d.status='DEFERRED')
 ORDER BY x.ordinal LIMIT 1;
 IF next_id IS NOT NULL AND v->'authorization_confirmed'='true'::jsonb THEN
  BEGIN PERFORM routing_private.check_remaining(p_route,next_id,clock_timestamp()); ok:=true;
  EXCEPTION WHEN OTHERS THEN blocked:=SQLERRM; ok:=false; END;
 END IF;
 SELECT coalesce(jsonb_agg(
   s.value || jsonb_build_object(
    'needs_reconciliation',CASE WHEN d.task_id IS NOT NULL THEN d.status='DEFERRED' ELSE c.claim_status='RECONCILIATION_REQUIRED' OR le.lease_status='RECONCILIATION_REQUIRED' END,
    'lease_expired_pending_recovery',d.task_id IS NULL AND c.claim_status='ACTIVE' AND le.lease_status='ACTIVE' AND le.expires_at<=clock_timestamp() AND NOT EXISTS(SELECT 1 FROM public.claim_reconciliation_cases rc WHERE rc.claim_id=t.claim_id AND rc.case_status IN('OPEN','MANUAL_REVIEW')),
    'deferred_for_reconciliation',COALESCE(d.status='DEFERRED',false),
    'deferred_status',d.status,
    'deferred_request_id',d.request_id,
    'can_defer',v->'authorization_confirmed'='true'::jsonb AND d.task_id IS NULL AND t.task_status IN('PLANNED','CONFIRMED') AND i.consumed_at IS NULL AND i.collected_at IS NULL AND c.claim_status='RECONCILIATION_REQUIRED' AND le.lease_status='RECONCILIATION_REQUIRED' AND EXISTS(SELECT 1 FROM public.claim_reconciliation_cases rc WHERE rc.claim_id=t.claim_id AND rc.case_status IN('OPEN','MANUAL_REVIEW')) AND (SELECT route_status FROM public.pickup_routes WHERE route_id=p_route) IN('AUTHORISED','IN_PROGRESS')  AND NOT EXISTS(SELECT 1 FROM resolution_private.cases rc WHERE rc.route_id=p_route AND rc.status IN('AWAITING_EVIDENCE','MANUAL_REVIEW')),
    'can_start',v->'authorization_confirmed'='true'::jsonb AND ok AND s.value->>'task_id'=next_id::text AND i.consumed_at IS NULL AND t.task_status IN('PLANNED','CONFIRMED'),
    'can_complete',s.value->>'can_complete'='true'
   ) ORDER BY (s.value->>'stop_order')::integer),'[]') INTO stops
 FROM jsonb_array_elements(v->'stops') s(value)
 JOIN public.pickup_tasks t ON t.task_id=(s.value->>'task_id')::uuid
 JOIN routing_private.items i ON i.task_id=t.task_id AND i.route_id=p_route
 JOIN public.donation_claims c ON c.claim_id=t.claim_id JOIN public.claim_leases le ON le.claim_id=t.claim_id
 LEFT JOIN routing_private.deferred_stops d ON d.route_id=p_route AND d.task_id=t.task_id;
 SELECT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=p_route AND d.status='RESOLVED_UNCOLLECTED')
  AND NOT EXISTS(SELECT 1 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) JOIN public.donation_claims c USING(claim_id) JOIN public.claim_leases le USING(claim_id)
   LEFT JOIN routing_private.deferred_stops d ON d.route_id=i.route_id AND d.task_id=i.task_id WHERE i.route_id=p_route
   AND NOT ((i.collected_at IS NOT NULL AND t.task_status='COLLECTED' AND c.claim_status='COMPLETED' AND le.lease_status='COMPLETED')
    OR (d.status='RESOLVED_UNCOLLECTED' AND i.released_at IS NOT NULL AND t.task_status='STALE' AND c.claim_status='RELEASED' AND le.lease_status='RELEASED')))
  AND NOT EXISTS(SELECT 1 FROM public.active_task_route_assignments a JOIN public.pickup_tasks at USING(task_id) JOIN routing_private.items ai USING(route_id,task_id) WHERE a.route_id=p_route AND NOT(at.task_status='COLLECTED' AND ai.collected_at IS NOT NULL))
  AND NOT EXISTS(SELECT 1 FROM resolution_private.cases rc WHERE rc.route_id=p_route AND rc.status IN('AWAITING_EVIDENCE','MANUAL_REVIEW'))
 INTO mixed_ready;
 v:=v||jsonb_build_object('stops',stops,'next_executable_task_id',next_id,'dispatch_block_reason',CASE WHEN ok THEN NULL WHEN blocked IS NOT NULL THEN to_jsonb(blocked) ELSE v->'dispatch_block_reason' END,
  'can_close',(v->'authorization_confirmed'='true'::jsonb) AND (coalesce((v->>'can_close')::boolean,false) OR mixed_ready),
  'can_cancel',coalesce((v->>'can_cancel')::boolean,false) AND NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=p_route),
  'closure_outcome',CASE WHEN mixed_ready THEN 'ABANDONED' WHEN coalesce((v->>'can_close')::boolean,false) THEN 'COMPLETED' ELSE NULL END,
  'awaiting_individual_reconciliation',next_id IS NULL AND EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=p_route AND d.status='DEFERRED') AND NOT EXISTS(SELECT 1 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) WHERE i.route_id=p_route AND i.released_at IS NULL AND i.collected_at IS NULL AND t.task_status<>'DISPATCHED' AND NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=i.route_id AND d.task_id=i.task_id AND d.status='DEFERRED')),
  'has_resolved_uncollected',EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=p_route AND d.status='RESOLVED_UNCOLLECTED'));
 RETURN v;
END $$;


--
-- Name: get_my_authorized_route_pre_deferral(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_authorized_route_pre_deferral(p_route uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE ngo uuid:=auth.uid(); b routing_private.bindings%rowtype; r public.pickup_routes%rowtype;
 next_id uuid; ready boolean:=false; authorized boolean; blocked text; rows jsonb; can_close boolean; can_cancel boolean; snap routing_private.snapshots%rowtype;
BEGIN
 SELECT * INTO b FROM routing_private.bindings WHERE route_id=p_route AND ngo_id=ngo;
 IF NOT FOUND OR ngo IS NULL THEN RAISE EXCEPTION 'OWNED_MANAGED_ROUTE_NOT_FOUND'; END IF;
 SELECT * INTO STRICT r FROM public.pickup_routes WHERE route_id=p_route;
 authorized:=b.closed_at IS NULL AND r.ngo_user_id=ngo AND r.vehicle_id=b.vehicle_id AND r.validation_reference=b.candidate_id::text
 AND r.route_status IN ('AUTHORISED','IN_PROGRESS') AND EXISTS(SELECT 1 FROM routing_private.candidates c JOIN routing_private.validations v USING(candidate_id)
 JOIN routing_private.snapshots s USING(snapshot_id) WHERE c.candidate_id=b.candidate_id AND v.candidate_digest=c.digest AND r.matrix_id=s.matrix_id::text);
 SELECT task_id INTO next_id FROM routing_private.items WHERE route_id=p_route AND collected_at IS NULL ORDER BY ordinal LIMIT 1;
 IF authorized AND next_id IS NOT NULL THEN
  BEGIN PERFORM routing_private.check_remaining(p_route,next_id,clock_timestamp()); ready:=true;
  EXCEPTION WHEN OTHERS THEN blocked:=SQLERRM; ready:=false; END;
 END IF;
 SELECT sn.* INTO STRICT snap FROM routing_private.candidates c JOIN routing_private.snapshots sn USING(snapshot_id) WHERE c.candidate_id=b.candidate_id;
 SELECT coalesce(jsonb_agg(jsonb_build_object('stop_order',i.ordinal,'task_id',i.task_id,'claim_id',t.claim_id,'task_status',t.task_status,
 'source_type',l.source_type,'title',d.title,'pickup_address',CASE WHEN authorized AND routing_private.coord_location_allowed(t.claim_id) THEN d.pickup_address ELSE NULL END,'pickup_latitude',CASE WHEN authorized AND routing_private.coord_location_allowed(t.claim_id) THEN (routing_private.snapshot_task(snap.body,t.task_id)->'listing'->>'pickup_latitude')::double precision ELSE NULL END,'pickup_longitude',CASE WHEN authorized AND routing_private.coord_location_allowed(t.claim_id) THEN (routing_private.snapshot_task(snap.body,t.task_id)->'listing'->>'pickup_longitude')::double precision ELSE NULL END,
 'pickup_road_node_id',CASE WHEN authorized AND routing_private.coord_location_allowed(t.claim_id) THEN routing_private.snapshot_task(snap.body,t.task_id)->'task'->>'pickup_road_node_id' ELSE NULL END,'load_kg',routing_private.snapshot_task(snap.body,t.task_id)->'task'->'load_kg','planned_arrival',ps.planned_arrival,'actual_started_at',i.consumed_at,
 'can_start',authorized AND ready AND i.task_id=next_id AND i.consumed_at IS NULL AND t.task_status='PLANNED',
 'can_complete',authorized AND i.consumed_at IS NOT NULL AND i.collected_at IS NULL AND t.task_status='DISPATCHED'
 AND c.claim_status='ACTIVE' AND le.lease_status='ACTIVE' AND le.expires_at>clock_timestamp()) ORDER BY i.ordinal),'[]') INTO rows
 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) JOIN public.listings l USING(listing_id)
 JOIN public.donation_claims c ON c.claim_id=t.claim_id JOIN public.claim_leases le ON le.claim_id=t.claim_id
 LEFT JOIN public.donations d ON d.donation_id=l.donation_id LEFT JOIN public.pickup_route_stops ps ON ps.route_id=i.route_id AND ps.task_id=i.task_id WHERE i.route_id=p_route;
 can_close:=authorized AND EXISTS(SELECT 1 FROM routing_private.items WHERE route_id=p_route) AND NOT EXISTS(
 SELECT 1 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) JOIN public.donation_claims c USING(claim_id) JOIN public.claim_leases le USING(claim_id)
 WHERE i.route_id=p_route AND (i.collected_at IS NULL OR t.task_status<>'COLLECTED' OR c.claim_status<>'COMPLETED' OR le.lease_status<>'COMPLETED'));
 can_cancel:=authorized AND b.started_at IS NULL AND NOT EXISTS(SELECT 1 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id)
 WHERE i.route_id=p_route AND (i.consumed_at IS NOT NULL OR t.task_status<>'PLANNED' OR routing_private.task_digest(routing_private.observe_task(t.task_id)) IS DISTINCT FROM i.observation_digest));
 RETURN jsonb_build_object('contract','geolock.ngo-routing.v1','ngo_id',ngo,'route_id',p_route,'server_now',clock_timestamp(),
 'candidate_id',b.candidate_id,'snapshot_id',snap.snapshot_id,'actual_started_at',b.started_at,
 'depot',jsonb_build_object('road_node_id',snap.body->'ngo'->>'road_node_id','latitude',snap.body->'ngo'->'latitude','longitude',snap.body->'ngo'->'longitude'),
 'vehicle_label',(SELECT x->>'vehicle_label' FROM jsonb_array_elements(snap.body->'vehicles') x WHERE x->>'vehicle_id'=b.vehicle_id::text),
 'total_load_kg',(SELECT coalesce(sum((routing_private.snapshot_task(snap.body,(x->>'task_id')::uuid)->'task'->>'load_kg')::numeric),0) FROM jsonb_array_elements(b.plan->'stops') x),
 'pickup_count',jsonb_array_length(b.plan->'stops'),
 'pickup_location_count',(SELECT count(DISTINCT x->>'location_id') FROM jsonb_array_elements(b.plan->'stops') x),
 'validation_status',CASE WHEN EXISTS(SELECT 1 FROM routing_private.candidates c JOIN routing_private.validations v USING(candidate_id) WHERE c.candidate_id=b.candidate_id AND v.candidate_digest=c.digest) THEN 'ATTESTED' ELSE 'NOT_CONFIRMED' END,
 'route_status',r.route_status,'vehicle_id',b.vehicle_id,'depot_road_node_id',b.plan->>'start_node_id','departure_at',b.departure_at,
 'total_distance_km',r.total_distance_km,'total_duration_min',r.total_duration_min,'authorization_confirmed',authorized,
 'dispatch_block_reason',blocked,'can_close',can_close,'can_cancel',can_cancel,'stops',rows);
END $$;


--
-- Name: get_my_claim_cards(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_claim_cards() RETURNS TABLE(claim_id uuid, listing_id uuid, claim_status text, claimed_at timestamp with time zone, lease_id uuid, lease_status text, lease_expires_at timestamp with time zone, task_status text, source_type text, listing_weight_kg numeric, title text, primary_image_path text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or not exists(select 1 from public.ngo_profiles
    where user_id=auth.uid() and active_flag) then raise exception 'ACTIVE_NGO_ONLY'; end if;
  return query
  select c.claim_id,c.listing_id,c.claim_status,c.claimed_at,le.lease_id,le.lease_status,
    le.expires_at,pt.task_status,l.source_type,l.listing_weight_kg,
    case when l.source_type='DIRECT_DONATION' then d.title else 'Community Hub Batch' end,
    case when di.storage_path is not null and public.can_read_geolock_donation_image(di.storage_path)
      then di.storage_path
      when bi.storage_path is not null and public.can_read_geolock_batch_image(bi.storage_path)
      then bi.storage_path
      when member_img.storage_path is not null and public.can_read_geolock_donation_image(member_img.storage_path)
      then member_img.storage_path end
  from public.donation_claims c join public.listings l using(listing_id)
  left join public.donations d on d.donation_id=l.donation_id
  left join public.hub_batches b on b.batch_id=l.batch_id
  left join public.claim_leases le using(claim_id)
  left join public.pickup_tasks pt using(claim_id)
  left join lateral(select i.storage_path from public.donation_images i
    where i.donation_id=d.donation_id and i.display_order=1 limit 1) di on true
  left join lateral(select i.storage_path from public.hub_batch_images i
    where i.batch_id=b.batch_id and i.is_primary limit 1) bi on true
  left join lateral(select i.storage_path from public.hub_batch_members m
    join public.donation_images i on i.donation_id=m.donation_id and i.display_order=1
    join public.donations md on md.donation_id=m.donation_id
    where m.batch_id=b.batch_id and m.membership_status='ACTIVE'
    order by md.created_at,md.donation_id limit 1) member_img on true
  where c.ngo_user_id=auth.uid() order by c.claimed_at desc;
end;
$$;


--
-- Name: get_my_claim_cards_v2(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_claim_cards_v2() RETURNS TABLE(claim_id uuid, listing_id uuid, claim_status text, claimed_at timestamp with time zone, lease_id uuid, lease_status text, lease_expires_at timestamp with time zone, task_status text, source_type text, listing_weight_kg numeric, title text, primary_image_path text, server_now timestamp with time zone, lease_is_expired boolean, lease_recovery_pending boolean)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare
  v_now constant timestamptz := statement_timestamp();
begin
  if auth.uid() is null or not exists(select 1 from public.ngo_profiles n
    where n.user_id=auth.uid() and n.active_flag) then
    raise exception 'ACTIVE_NGO_ONLY';
  end if;
  return query
  select c.claim_id,c.listing_id,c.claim_status,c.claimed_at,
    c.lease_id,c.lease_status,c.lease_expires_at,c.task_status,
    c.source_type,c.listing_weight_kg,c.title,c.primary_image_path,
    v_now,
    c.lease_expires_at <= v_now,
    coalesce(c.claim_status='ACTIVE' and c.lease_status='ACTIVE'
      and c.lease_expires_at <= v_now,false)
  from public.get_my_claim_cards() c
  order by c.claimed_at desc;
end;
$$;


--
-- Name: get_my_claim_coordination(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_claim_coordination(p_claim uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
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
END $$;


--
-- Name: get_my_claim_reconciliation_receipt(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_claim_reconciliation_receipt(p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE actor uuid:=auth.uid(); r record;
BEGIN
 IF actor IS NULL OR p_request IS NULL THEN RAISE EXCEPTION 'AUTHENTICATION_AND_REQUEST_REQUIRED'; END IF;
 SELECT e.request_id,e.case_id,e.actor_user_id,e.handover_confirmed,e.response,cl.claim_id,l.source_type
 INTO r FROM public.claim_reconciliation_evidence e JOIN public.claim_reconciliation_cases c USING(case_id)
 JOIN public.donation_claims cl ON cl.claim_id=c.claim_id JOIN public.listings l ON l.listing_id=cl.listing_id
 LEFT JOIN public.donations d ON d.donation_id=l.donation_id
 LEFT JOIN public.hub_batches hb ON hb.batch_id=l.batch_id LEFT JOIN public.community_hubs h USING(hub_id)
 JOIN public.user_profiles u ON u.user_id=actor
 WHERE e.request_id=p_request AND e.actor_user_id=actor AND
  ((u.role='NGO' AND cl.ngo_user_id=actor) OR
   (l.source_type='DIRECT_DONATION' AND u.role='DONOR' AND d.donor_user_id=actor) OR
   (l.source_type='HUB_BATCH' AND u.role='HUB_ADMIN' AND h.admin_user_id=actor));
 IF NOT FOUND THEN RETURN jsonb_build_object('found',false,'request_id',p_request); END IF;
 RETURN jsonb_build_object('found',true,'request_id',r.request_id,'case_id',r.case_id,'claim_id',r.claim_id,
  'handover_confirmed',r.handover_confirmed,'result',r.response);
END $$;


--
-- Name: get_my_claims(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_claims() RETURNS TABLE(claim_id uuid, listing_id uuid, claim_status text, claimed_at timestamp with time zone, lease_id uuid, lease_status text, lease_expires_at timestamp with time zone, task_status text, source_type text, listing_weight_kg numeric)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists(select 1 from public.ngo_profiles where user_id=auth.uid() and active_flag) then
    raise exception 'ACTIVE_NGO_ONLY';
  end if;
  return query select c.claim_id,c.listing_id,c.claim_status,c.claimed_at,
    le.lease_id,le.lease_status,le.expires_at,pt.task_status,l.source_type,l.listing_weight_kg
  from public.donation_claims c
  join public.listings l using(listing_id)
  left join public.claim_leases le using(claim_id)
  left join public.pickup_tasks pt using(claim_id)
  where c.ngo_user_id=auth.uid()
  order by c.claimed_at desc;
end;
$$;


--
-- Name: get_my_coordination_receipt(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_coordination_receipt(p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE r resolution_private.requests%rowtype; actor text:=resolution_private.actor_key(); BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended('route-resolution-request:'||actor||':'||p_request,0));
 SELECT * INTO r FROM resolution_private.requests WHERE actor_key=actor AND request_id=p_request AND operation IN('CLAIM_SUBMIT_V2','CLAIM_RESOLVE','CLAIM_REVIEW','VEHICLE_CHECKPOINT');
 RETURN jsonb_build_object('found',FOUND,'request_id',p_request,'result',r.result);
END $$;


--
-- Name: get_my_deferred_pickup_receipt(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_deferred_pickup_receipt(p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE ngo uuid:=auth.uid(); r routing_private.deferred_requests%rowtype;
BEGIN
 IF ngo IS NULL OR p_request IS NULL THEN RAISE EXCEPTION 'AUTHENTICATION_AND_REQUEST_REQUIRED'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('defer-pickup:'||ngo::text||':'||p_request::text,0));
 SELECT * INTO r FROM routing_private.deferred_requests WHERE ngo_id=ngo AND request_id=p_request;
 IF NOT FOUND THEN RETURN jsonb_build_object('found',false,'request_id',p_request); END IF;
 RETURN jsonb_build_object('found',true,'request_id',p_request,'route_id',r.route_id,'task_id',r.task_id,'result',r.result);
END $$;


--
-- Name: get_my_donation_claim_reconciliation(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_donation_claim_reconciliation(p_donation uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE actor uuid:=auth.uid(); result jsonb;
BEGIN
 IF actor IS NULL OR NOT EXISTS(
  SELECT 1 FROM public.donations d JOIN public.user_profiles u ON u.user_id=d.donor_user_id
  JOIN public.donor_profiles dp ON dp.user_id=d.donor_user_id
  WHERE d.donation_id=p_donation AND d.donor_user_id=actor AND u.role='DONOR')
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='DONATION_NOT_FOUND_OR_FORBIDDEN'; END IF;

 WITH history AS MATERIALIZED (
  SELECT c.claim_id,c.ngo_user_id,c.claim_status,l.listing_id,l.listing_status,l.source_type,
   d.donation_id,d.title,le.lease_status,le.expires_at,t.task_id,t.task_status,
   i.route_id,rc.case_id,rc.case_status,rc.opened_at,rc.resolved_at,
   (c.listing_id=l.listing_id AND l.donation_id=p_donation AND l.source_type='DIRECT_DONATION'
    AND d.donor_user_id=actor AND t.claim_id=c.claim_id AND t.listing_id=l.listing_id
    AND le.claim_id=c.claim_id AND (rc.case_id IS NULL OR
     (rc.claim_id=c.claim_id AND rc.listing_id=l.listing_id AND rc.donation_id=p_donation AND rc.source_type='DIRECT_DONATION'))) IS TRUE AS binding_valid
  FROM public.donations d
  JOIN public.listings l ON l.donation_id=d.donation_id AND l.source_type='DIRECT_DONATION'
  JOIN public.donation_claims c ON c.listing_id=l.listing_id
  JOIN public.pickup_tasks t ON t.claim_id=c.claim_id
  LEFT JOIN public.claim_leases le ON le.claim_id=c.claim_id
  LEFT JOIN routing_private.items i ON i.task_id=t.task_id AND i.released_at IS NULL
  LEFT JOIN public.claim_reconciliation_cases rc ON rc.claim_id=c.claim_id
  WHERE d.donation_id=p_donation AND d.donor_user_id=actor
 ), scoped AS (
  SELECT count(*) AS total,count(*) FILTER(WHERE case_status IN('OPEN','MANUAL_REVIEW')) AS open_count,
   coalesce(bool_and(binding_valid),true) AS all_valid FROM history
 ), decorated AS (
  SELECT h.*,de.handover_confirmed AS donor_handover,de.submitted_at AS donor_submitted_at,
   de.response AS donor_response,ne.handover_confirmed AS ngo_handover,ne.submitted_at AS ngo_submitted_at,
   ne.response AS ngo_response,
   CASE
    WHEN s.total>20 THEN 'HISTORY_TRUNCATED'
    WHEN NOT s.all_valid THEN 'ASSOCIATION_CONFLICT'
    WHEN s.open_count>1 THEN 'MULTIPLE_OPEN_CLAIM_CASES'
    WHEN case_status IN('RESOLVED_COLLECTED','RESOLVED_RELEASED') THEN 'RESOLVED_READ_ONLY'
    WHEN case_id IS NULL AND claim_status='ACTIVE' AND lease_status='ACTIVE' AND expires_at<=clock_timestamp() THEN 'WAITING_FOR_EXPIRY_RECOVERY'
    WHEN case_id IS NULL THEN 'NO_OPEN_RECONCILIATION'
    WHEN case_status<>'OPEN' THEN 'MANUAL_REVIEW_OR_TERMINAL'
    WHEN claim_status<>'RECONCILIATION_REQUIRED' OR lease_status<>'RECONCILIATION_REQUIRED'
     OR listing_status<>'CLAIMED' OR task_status NOT IN('CONFIRMED','PLANNED','DISPATCHED','COLLECTED') THEN 'PICKUP_STATE_REQUIRES_REVIEW'
    WHEN de.request_id IS NOT NULL THEN 'DONOR_EVIDENCE_ALREADY_RECORDED'
    ELSE NULL END AS blocker
  FROM history h CROSS JOIN scoped s
  LEFT JOIN LATERAL (SELECT e.request_id,e.handover_confirmed,e.submitted_at,e.response FROM routing_private.coord_current_evidence e
   WHERE e.case_id=h.case_id AND e.actor_user_id=actor ORDER BY e.submitted_at DESC LIMIT 1) de ON true
  LEFT JOIN LATERAL (SELECT e.handover_confirmed,e.submitted_at,e.response FROM routing_private.coord_current_evidence e
   WHERE e.case_id=h.case_id AND e.actor_user_id=h.ngo_user_id ORDER BY e.submitted_at DESC LIMIT 1) ne ON true
 )
 SELECT jsonb_build_object('contract','geolock.donor-claim-reconciliation.v1','donation_id',p_donation,
  'title',(SELECT title FROM public.donations WHERE donation_id=p_donation),'server_now',statement_timestamp(),
  'history_truncated',s.total>20,'association_conflict',NOT s.all_valid OR s.open_count>1,
  'contexts',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'donation_id',x.donation_id,'claim_id',x.claim_id,'listing_id',x.listing_id,'task_id',x.task_id,'route_id',x.route_id,
   'case_id',x.case_id,'case_status',x.case_status,'opened_at',x.opened_at,'resolved_at',x.resolved_at,
   'claim_status',x.claim_status,'lease_status',x.lease_status,'lease_expires_at',x.expires_at,
   'task_status',x.task_status,'source_type',x.source_type,'can_submit_evidence',x.blocker IS NULL,
   'blocking_reason',x.blocker,
   'donor_evidence',jsonb_build_object('handover_confirmed',x.donor_handover,'submitted_at',x.donor_submitted_at,'response',x.donor_response),
   'ngo_evidence',jsonb_build_object('handover_confirmed',x.ngo_handover,'submitted_at',x.ngo_submitted_at,'response',x.ngo_response),
   'allowed_assertions',CASE WHEN x.blocker IS NULL THEN jsonb_build_array('COLLECTED','NOT_COLLECTED') ELSE '[]'::jsonb END
  ) ORDER BY x.opened_at DESC NULLS LAST,x.claim_id) FROM decorated x),'[]'::jsonb))
 INTO result FROM scoped s;
 RETURN result;
END $$;


--
-- Name: get_my_donation_coordination(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_donation_coordination(p_donation uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.donations
    WHERE donation_id = p_donation
      AND donor_user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'DONATION_OWNER_REQUIRED';
  END IF;

  RETURN jsonb_build_object(
    'donation_id', p_donation,
    'contexts', (
      SELECT coalesce(
        jsonb_agg(public.get_my_claim_coordination(x.claim_id)),
        '[]'::jsonb
      )
      FROM (
        SELECT rc.claim_id
        FROM public.claim_reconciliation_cases rc
        JOIN public.donation_claims c
          ON c.claim_id = rc.claim_id
         AND c.listing_id = rc.listing_id
        JOIN public.listings l
          ON l.listing_id = c.listing_id
         AND l.listing_id = rc.listing_id
         AND (
           rc.donation_id IS NULL
           OR l.donation_id = rc.donation_id
         )
         AND l.source_type = rc.source_type
        WHERE l.donation_id = p_donation
          AND l.source_type = 'DIRECT_DONATION'
        ORDER BY (rc.resolved_at IS NULL) DESC, rc.opened_at DESC
        LIMIT 10
      ) x
    )
  );
END
$$;


--
-- Name: get_my_donation_dashboard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_donation_dashboard() RETURNS TABLE(donation_id uuid, title text, donation_status text, collection_path text, total_weight_kg numeric, created_at timestamp with time zone, hub_name text, reservation_status text, listing_status text, receipt_status text, inventory_status text, item_count bigint, primary_image_path text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists(select 1 from public.donor_profiles dp where dp.user_id=auth.uid()) then
    raise exception 'DONOR_ONLY';
  end if;
  return query
  select d.donation_id,d.title,d.donation_status,d.collection_path,
    d.total_weight_kg,d.created_at,latest.hub_name,latest.reservation_status,
    l.listing_status,latest.receipt_status,hi.inventory_status,
    (select count(*) from public.donation_items di where di.donation_id=d.donation_id),
    img.storage_path
  from public.donations d
  left join lateral (
    select dl.* from public.listings dl
    where (dl.source_type='DIRECT_DONATION' and dl.donation_id=d.donation_id)
      or (dl.source_type='HUB_BATCH' and exists(select 1 from public.hub_batch_members m
        where m.batch_id=dl.batch_id and m.donation_id=d.donation_id and m.membership_status='ACTIVE'))
    limit 1
  ) l on true
  left join public.hub_inventory hi on hi.donation_id=d.donation_id
  left join lateral (
    select h.hub_name,r.reservation_status,hr.receipt_status
    from public.hub_reservations r
    join public.community_hubs h using(hub_id)
    left join public.hub_receipts hr on hr.reservation_id=r.reservation_id
    where r.donation_id=d.donation_id
    order by r.reserved_at desc limit 1
  ) latest on true
  left join lateral (
    select i.storage_path from public.donation_images i
    where i.donation_id=d.donation_id and i.owner_user_id=auth.uid() and i.is_primary
    limit 1
  ) img on true
  where d.donor_user_id=auth.uid()
  order by d.created_at desc,d.donation_id;
end;
$$;


--
-- Name: get_my_donation_dashboard_v2(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_donation_dashboard_v2() RETURNS TABLE(donation_id uuid, title text, donation_status text, collection_path text, total_weight_kg numeric, created_at timestamp with time zone, hub_name text, reservation_status text, reservation_effective_status text, reservation_expires_at timestamp with time zone, listing_status text, receipt_status text, inventory_status text, item_count bigint, primary_image_path text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists(select 1 from public.donor_profiles dp where dp.user_id=auth.uid())
  then raise exception 'DONOR_ONLY'; end if;
  return query
  select d.donation_id,d.title,d.donation_status,d.collection_path,
    d.total_weight_kg,d.created_at,latest.hub_name,latest.reservation_status,
    case when latest.reservation_status='ACTIVE'
      and latest.reservation_expires_at<=statement_timestamp() then 'EXPIRED'
      else latest.reservation_status end,
    latest.reservation_expires_at,l.listing_status,latest.receipt_status,
    hi.inventory_status,
    (select count(*) from public.donation_items di where di.donation_id=d.donation_id),
    img.storage_path
  from public.donations d
  left join lateral (
    select dl.* from public.listings dl
    where (dl.source_type='DIRECT_DONATION' and dl.donation_id=d.donation_id)
      or (dl.source_type='HUB_BATCH' and exists(select 1 from public.hub_batch_members m
        where m.batch_id=dl.batch_id and m.donation_id=d.donation_id and m.membership_status='ACTIVE'))
    limit 1
  ) l on true
  left join public.hub_inventory hi on hi.donation_id=d.donation_id
  left join lateral (
    select h.hub_name,r.reservation_status,r.expires_at as reservation_expires_at,
      hr.receipt_status
    from public.hub_reservations r join public.community_hubs h using(hub_id)
    left join public.hub_receipts hr on hr.reservation_id=r.reservation_id
    where r.donation_id=d.donation_id
    order by r.reserved_at desc,r.reservation_id desc limit 1
  ) latest on true
  left join lateral (
    select i.storage_path from public.donation_images i
    where i.donation_id=d.donation_id and i.owner_user_id=auth.uid() and i.is_primary
    limit 1
  ) img on true
  where d.donor_user_id=auth.uid()
  order by d.created_at desc,d.donation_id;
end;
$$;


--
-- Name: get_my_donation_dashboard_v3(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_donation_dashboard_v3() RETURNS TABLE(donation_id uuid, title text, donation_status text, collection_path text, total_weight_kg numeric, created_at timestamp with time zone, hub_name text, reservation_status text, reservation_effective_status text, reservation_expires_at timestamp with time zone, listing_status text, receipt_status text, inventory_status text, item_count bigint, primary_image_path text, total_item_quantity bigint)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists(select 1 from public.donor_profiles dp where dp.user_id=auth.uid())
  then raise exception 'DONOR_ONLY'; end if;
  return query
  select d.donation_id,d.title,d.donation_status,d.collection_path,
    d.total_weight_kg,d.created_at,latest.hub_name,latest.reservation_status,
    case when latest.reservation_status='ACTIVE'
      and latest.reservation_expires_at<=statement_timestamp() then 'EXPIRED'
      else latest.reservation_status end,
    latest.reservation_expires_at,l.listing_status,latest.receipt_status,
    hi.inventory_status,
    items.item_count,
    img.storage_path,
    items.total_quantity
  from public.donations d
  cross join lateral (
    select count(*) as item_count, sum(di.quantity) as total_quantity
    from public.donation_items di where di.donation_id = d.donation_id
  ) items
  left join lateral (
    select dl.* from public.listings dl
    where (dl.source_type='DIRECT_DONATION' and dl.donation_id=d.donation_id)
      or (dl.source_type='HUB_BATCH' and exists(select 1 from public.hub_batch_members m
        where m.batch_id=dl.batch_id and m.donation_id=d.donation_id and m.membership_status='ACTIVE'))
    limit 1
  ) l on true
  left join public.hub_inventory hi on hi.donation_id=d.donation_id
  left join lateral (
    select h.hub_name,r.reservation_status,r.expires_at as reservation_expires_at,
      hr.receipt_status
    from public.hub_reservations r join public.community_hubs h using(hub_id)
    left join public.hub_receipts hr on hr.reservation_id=r.reservation_id
    where r.donation_id=d.donation_id
    order by r.reserved_at desc,r.reservation_id desc limit 1
  ) latest on true
  left join lateral (
    select i.storage_path from public.donation_images i
    where i.donation_id=d.donation_id and i.owner_user_id=auth.uid() and i.is_primary
    limit 1
  ) img on true
  where d.donor_user_id=auth.uid()
  order by d.created_at desc,d.donation_id;
end;
$$;


--
-- Name: get_my_donation_detail(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_donation_detail(p_donation uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_result jsonb;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists(select 1 from public.donor_profiles dp where dp.user_id=auth.uid())
  then raise exception 'DONOR_ONLY'; end if;
  select jsonb_build_object(
    'donation_id',d.donation_id,'title',d.title,'description',d.description,
    'status',d.donation_status,'donation_status',d.donation_status,
    'collection_path',d.collection_path,'total_weight_kg',d.total_weight_kg,
    'pickup_address',d.pickup_address,'latitude',d.latitude,'longitude',d.longitude,
    'availability_start',d.availability_start,'availability_end',d.availability_end,
    'created_at',d.created_at,'updated_at',d.updated_at,
    'listing_status',l.listing_status,
    'road_node_status',case when l.listing_id is null then null
      when l.pickup_road_node_id is null then case when public.geolock_active_road_snapshot() is null then 'PENDING_NODE' else 'NOT_ROUTABLE' end else 'READY' end,
    'items',coalesce((select jsonb_agg(jsonb_build_object(
      'item_id',i.item_id,'category_id',i.category_id,'category',c.category_name,
      'item_name',i.item_name,'description',i.description,'quantity',i.quantity,
      'unit_label',i.unit_label,'unit_weight_kg',i.unit_weight_kg,
      'item_condition',i.item_condition) order by i.created_at,i.item_id)
      from public.donation_items i join public.donation_categories c using(category_id)
      where i.donation_id=d.donation_id),'[]'::jsonb),
    'hub_reservations',coalesce((select jsonb_agg(jsonb_build_object(
      'reservation_id',r.reservation_id,'hub_id',r.hub_id,'hub_name',h.hub_name,
      'status',r.reservation_status,
      'effective_status',case when r.reservation_status='ACTIVE'
        and r.expires_at<=statement_timestamp() then 'EXPIRED'
        else r.reservation_status end,
      'reserved_weight_kg',r.reserved_weight_kg,'reserved_at',r.reserved_at,
      'expires_at',r.expires_at,'receipt_status',hr.receipt_status,
      'received_weight_kg',hr.received_weight_kg,'received_at',hr.received_at)
      order by r.reserved_at desc,r.reservation_id desc)
      from public.hub_reservations r join public.community_hubs h using(hub_id)
      left join public.hub_receipts hr on hr.reservation_id=r.reservation_id
      where r.donation_id=d.donation_id),'[]'::jsonb)
  ) into v_result
  from public.donations d
  left join lateral (
    select dl.* from public.listings dl
    where (dl.source_type='DIRECT_DONATION' and dl.donation_id=d.donation_id)
      or (dl.source_type='HUB_BATCH' and exists(select 1 from public.hub_batch_members m
        where m.batch_id=dl.batch_id and m.donation_id=d.donation_id and m.membership_status='ACTIVE'))
    limit 1
  ) l on true
  where d.donation_id=p_donation and d.donor_user_id=auth.uid();
  return v_result;
end;
$$;


--
-- Name: get_my_donation_items(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_donation_items(p_donation uuid) RETURNS TABLE(donation_id uuid, item_id uuid, item_position smallint, item_name text, category_name text, quantity integer, unit_label text, unit_weight_kg numeric, item_condition text, item_description text, photo_image_id uuid, photo_path text, photo_content_type text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
#variable_conflict use_column
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists(select 1 from public.donor_profiles dp where dp.user_id=auth.uid()) then
    raise exception 'DONOR_ONLY';
  end if;
  if not exists(select 1 from public.donations d
                where d.donation_id=p_donation and d.donor_user_id=auth.uid()) then
    raise exception 'DONATION_NOT_FOUND_OR_FORBIDDEN';
  end if;
  return query
  select i.donation_id, i.item_id, i.item_position, i.item_name, c.category_name, i.quantity,
         i.unit_label, i.unit_weight_kg, i.item_condition, i.description, img.image_id,
         case when public.can_read_geolock_donation_image(img.storage_path) then img.storage_path end,
         case when public.can_read_geolock_donation_image(img.storage_path) then img.content_type end
  from public.donation_items i
  join public.donation_categories c on c.category_id = i.category_id
  left join public.donation_images img on img.item_id = i.item_id
  where i.donation_id = p_donation
  order by i.item_position nulls last, i.created_at, i.item_id;
end;
$$;


--
-- Name: get_my_donation_route_resolution(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_donation_route_resolution(p_donation uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE actor uuid := auth.uid(); result jsonb;
BEGIN
 -- Identical denial for absent, foreign, null, non-donor and unauthenticated input.
 IF actor IS NULL OR NOT EXISTS (
  SELECT 1 FROM public.donations d
  JOIN public.donor_profiles dp ON dp.user_id=d.donor_user_id
  JOIN public.user_profiles u ON u.user_id=dp.user_id AND u.role='DONOR'
  WHERE d.donation_id=p_donation AND d.donor_user_id=actor
 ) THEN
  RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='DONATION_NOT_FOUND_OR_FORBIDDEN';
 END IF;

 -- One stable MVCC snapshot. Never depend on removable active assignments.
 WITH history AS MATERIALIZED (
  SELECT c.claim_id,t.task_id,b.route_id,b.created_at,
   c.claim_status,le.lease_status,t.task_status,pr.route_status,
   rc.case_id,rc.version AS case_version,rc.status AS resolution_status,
   rc.resolved_at,ri.initial_class,cc.case_status AS claim_reconciliation_status,
   cc.resolved_at AS claim_resolved_at,rel.disposition,rel.released_at,
   (c.listing_id=t.listing_id AND c.ngo_user_id=b.ngo_id
    AND pr.ngo_user_id=b.ngo_id AND le.claim_id IS NOT NULL
    AND (cc.case_id IS NULL OR (cc.listing_id=l.listing_id
      AND cc.source_type='DIRECT_DONATION' AND cc.donation_id=p_donation)) AND
    (rc.case_id IS NULL OR (rc.ngo_id=b.ngo_id AND ri.claim_id=c.claim_id
      AND ri.source_actor=actor AND ri.source_role='DONOR'))) IS TRUE AS binding_valid,
   CASE WHEN rc.case_id IS NOT NULL THEN rc.status<>'RESOLVED'
    ELSE b.closed_at IS NULL AND it.released_at IS NULL
      AND t.task_status IN ('PLANNED','DISPATCHED') END AS unresolved,
   b.ngo_id
  FROM public.listings l
  JOIN public.donation_claims c ON c.listing_id=l.listing_id
  JOIN public.pickup_tasks t ON t.claim_id=c.claim_id
  LEFT JOIN public.claim_leases le ON le.claim_id=c.claim_id
  JOIN routing_private.items it ON it.task_id=t.task_id
  JOIN routing_private.bindings b ON b.route_id=it.route_id
  JOIN public.pickup_routes pr ON pr.route_id=b.route_id
  LEFT JOIN resolution_private.cases rc ON rc.route_id=b.route_id
  LEFT JOIN resolution_private.items ri ON ri.case_id=rc.case_id AND ri.task_id=t.task_id
  LEFT JOIN public.claim_reconciliation_cases cc ON cc.claim_id=c.claim_id
  LEFT JOIN resolution_private.releases rel ON rel.case_id=rc.case_id AND rel.task_id=t.task_id
  WHERE l.donation_id=p_donation AND l.source_type='DIRECT_DONATION'
 ), scope AS (
  SELECT count(*) AS total, count(*) FILTER (WHERE unresolved) AS unresolved_count,
   coalesce(bool_and(binding_valid),true) AS valid FROM history
 ), bounded AS (
  SELECT * FROM history ORDER BY created_at DESC,route_id,task_id LIMIT 20
 ), decorated AS (
  SELECT h.*, de.assertion AS donor_assertion,de.version AS donor_version,
   de.created_at AS donor_submitted_at,ne.assertion AS ngo_assertion,
   ne.version AS ngo_version,ne.created_at AS ngo_submitted_at,
   CASE WHEN s.total>20 THEN 'HISTORY_TRUNCATED'
    WHEN NOT s.valid THEN 'ASSOCIATION_CONFLICT'
    WHEN s.unresolved_count>1 THEN 'MULTIPLE_UNRESOLVED_ASSOCIATIONS'
    WHEN NOT cfg.enabled THEN 'RESOLUTION_DISABLED'
    WHEN h.case_id IS NULL THEN 'AWAITING_NGO_REPORT'
    WHEN h.resolution_status='RESOLVED' THEN 'TERMINAL_READ_ONLY'
    WHEN h.initial_class NOT IN ('NEVER_STARTED','DISPATCHED')
      OR h.task_status NOT IN ('PLANNED','DISPATCHED')
      OR h.claim_status<>'RECONCILIATION_REQUIRED'
      OR h.lease_status<>'RECONCILIATION_REQUIRED'
      OR coalesce(h.claim_reconciliation_status,'') NOT IN ('OPEN','MANUAL_REVIEW')
      THEN 'PICKUP_STATE_REQUIRES_REVIEW'
    ELSE NULL END AS blocker
  FROM bounded h CROSS JOIN scope s CROSS JOIN resolution_private.config cfg
  LEFT JOIN LATERAL (
   SELECT e.assertion,e.version,e.created_at FROM resolution_private.evidence e
   WHERE h.binding_valid AND e.case_id=h.case_id AND e.task_id=h.task_id
    AND e.actor_id=actor ORDER BY e.version DESC LIMIT 1
  ) de ON true
  LEFT JOIN LATERAL (
   SELECT e.assertion,e.version,e.created_at FROM resolution_private.evidence e
   WHERE h.binding_valid AND e.case_id=h.case_id AND e.task_id=h.task_id
    AND e.actor_id=h.ngo_id ORDER BY e.version DESC LIMIT 1
  ) ne ON true
  WHERE cfg.singleton
 )
 SELECT jsonb_build_object(
  'contract','geolock.donor-route-resolution.v1','donation_id',p_donation,
  'title',(SELECT d.title FROM public.donations d WHERE d.donation_id=p_donation),
  'server_now',statement_timestamp(),
  'enabled',coalesce((SELECT enabled FROM resolution_private.config WHERE singleton),false),
  'history_truncated',s.total>20,'association_conflict',NOT s.valid OR s.unresolved_count>1,
  'contexts',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'claim_id',x.claim_id,'task_id',x.task_id,'route_id',x.route_id,
   'case_id',x.case_id,'case_version',x.case_version,'initial_class',x.initial_class,
   'claim_status',x.claim_status,'lease_status',x.lease_status,'task_status',x.task_status,
   'route_status',x.route_status,'resolution_status',x.resolution_status,
   'claim_reconciliation_status',x.claim_reconciliation_status,
   'disposition',x.disposition,'resolved_at',x.resolved_at,
   'claim_resolved_at',x.claim_resolved_at,'released_at',x.released_at,
   'donor_evidence',jsonb_build_object('assertion',x.donor_assertion,'version',x.donor_version,'submitted_at',x.donor_submitted_at),
   'ngo_evidence',jsonb_build_object('assertion',x.ngo_assertion,'version',x.ngo_version,'submitted_at',x.ngo_submitted_at),
   'can_submit_evidence',x.blocker IS NULL,'blocking_reason',x.blocker,
   'allowed_assertions',CASE WHEN x.blocker IS NOT NULL THEN '[]'::jsonb
    WHEN x.initial_class='NEVER_STARTED' THEN jsonb_build_array('NO_HANDOVER_SOURCE_RETAINS_GOODS','UNKNOWN_CUSTODY')
    ELSE jsonb_build_array('NO_HANDOVER_SOURCE_RETAINS_GOODS','HANDOVER_TO_NGO_CONFIRMED','UNKNOWN_CUSTODY') END
  ) ORDER BY x.created_at DESC,x.route_id,x.task_id) FROM decorated x),'[]'::jsonb)
 ) INTO result FROM scope s;
 RETURN result;
END $$;


--
-- Name: get_my_donations(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_donations() RETURNS TABLE(donation_id uuid, title text, donation_status text, collection_path text, total_weight_kg numeric, created_at timestamp with time zone, hub_name text, reservation_status text, listing_routing_status text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then
    raise exception 'UNAUTHENTICATED';
  end if;
  if not exists (
    select 1 from public.donor_profiles dp where dp.user_id = auth.uid()
  ) then
    raise exception 'DONOR_ONLY';
  end if;

  return query
  select d.donation_id, d.title, d.donation_status, d.collection_path,
    d.total_weight_kg, d.created_at,
    latest.hub_name, latest.reservation_status,
    case
      when l.listing_id is null then null::text
      when l.pickup_road_node_id is null then
        case when public.geolock_active_road_snapshot() is null then 'PENDING_NODE'::text else 'NOT_ROUTABLE'::text end
      else 'READY'::text
    end as listing_routing_status
  from public.donations d
  left join lateral (
    select h.hub_name, r.reservation_status
    from public.hub_reservations r
    join public.community_hubs h using (hub_id)
    where r.donation_id = d.donation_id
    order by r.reserved_at desc
    limit 1
  ) latest on true
  left join public.listings l
    on l.donation_id = d.donation_id
   and l.source_type = 'DIRECT_DONATION'
  where d.donor_user_id = auth.uid()
  order by d.created_at desc, d.donation_id;
end;
$$;


--
-- Name: get_my_hub_activity(uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_activity(p_hub uuid, p_limit integer DEFAULT 50) RETURNS TABLE(event_key text, event_type text, occurred_at timestamp with time zone, title text, message text, donation_id uuid, batch_id uuid, needs_action boolean)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
#variable_conflict use_column
declare v_since timestamptz := statement_timestamp() - interval '30 days';
begin
  perform public.geolock_assert_my_hub(p_hub);
  return query
  with res as (
    select r.*, d.title, d.updated_at as donation_updated_at,
      public.geolock_hub_dropoff_status(r.reservation_status, r.expires_at,
        exists (select 1 from public.hub_receipts hr where hr.reservation_id = r.reservation_id)) as eff
    from public.hub_reservations r join public.donations d using (donation_id)
    where r.hub_id = p_hub and r.reserved_at > v_since - interval '1 day'
  ), claims as (
    select c.*, b.batch_id, trim_scale(b.batch_weight_kg) as batch_kg, cat.category_name,
      coalesce(n.ngo_name, 'An NGO') as ngo
    from public.hub_batches b
    join public.listings l on l.batch_id = b.batch_id
    join public.donation_claims c on c.listing_id = l.listing_id
    left join public.ngo_profiles n on n.user_id = c.ngo_user_id
    left join public.donation_categories cat on cat.category_id = b.batch_category_id
    where b.hub_id = p_hub
  ), ev as (
    select 'BOOKED:' || x.reservation_id as k, 'DROP_OFF_BOOKED' as t, x.reserved_at as at,
      'New drop-off booked' as ti,
      format('%s · %s kg · ref %s · arrive before %s', x.title, trim_scale(x.reserved_weight_kg),
        public.geolock_hub_reference(x.reservation_id),
        to_char(x.expires_at at time zone 'Asia/Kuala_Lumpur', 'HH24:MI')) as msg,
      x.donation_id as did, null::uuid as bid, x.eff = 'AWAITING' as act
    from res x
    union all
    select 'EXPIRED:' || x.reservation_id, 'DROP_OFF_EXPIRED', x.expires_at,
      'Drop-off not made',
      format('%s · reservation expired, %s kg released', x.title, trim_scale(x.reserved_weight_kg)),
      x.donation_id, null, false
    from res x where x.eff = 'EXPIRED'
    union all
    select 'CANCELLED:' || x.reservation_id, 'DROP_OFF_CANCELLED',
      coalesce((select max(a.occurred_at) from public.audit_events a
        where a.entity_type = 'DONATION' and a.entity_id = x.donation_id
          and a.event_type like 'CANCEL%' and a.outcome = 'SUCCESS'), x.donation_updated_at),
      'Donor cancelled', format('%s · %s kg released', x.title, trim_scale(x.reserved_weight_kg)),
      x.donation_id, null, false
    from res x where x.eff = 'CANCELLED'
    union all
    select 'RECEIVED:' || hr.receipt_id, 'DONATION_RECEIVED', hr.received_at,
      'Donation received', format('%s · %s kg stored', d.title, trim_scale(hr.received_weight_kg)),
      hr.donation_id, null, false
    from public.hub_receipts hr join public.donations d using (donation_id)
    where hr.hub_id = p_hub
    union all
    select 'PUBLISHED:' || b.batch_id, 'BATCH_PUBLISHED', b.published_at,
      'Batch listed for NGOs',
      format('%s donations · %s kg · %s', b.batch_donation_count, trim_scale(b.batch_weight_kg),
        coalesce(cat.category_name, 'batch')),
      null, b.batch_id, false
    from public.hub_batches b
    left join public.donation_categories cat on cat.category_id = b.batch_category_id
    where b.hub_id = p_hub and b.published_at is not null
    union all
    select 'CLAIMED:' || c.claim_id, 'BATCH_CLAIMED', c.claimed_at, 'Batch claimed',
      format('%s claimed the %s batch (%s kg)', c.ngo, coalesce(c.category_name, ''),
        c.batch_kg),
      null, c.batch_id, c.claim_status = 'ACTIVE'
    from claims c
    union all
    select 'PICKUP:' || c.claim_id, 'PICKUP_STARTED', a.occurred_at, 'NGO on the way',
      format('%s started the pickup of the %s batch', c.ngo, coalesce(c.category_name, '')),
      null, c.batch_id, c.claim_status = 'ACTIVE'
    from claims c
    join lateral (select max(a1.occurred_at) as occurred_at from public.audit_events a1
      where a1.entity_type = 'CLAIM' and a1.entity_id = c.claim_id
        and a1.event_type = 'START_PICKUP' and a1.outcome = 'SUCCESS') a on a.occurred_at is not null
    union all
    select 'CLOSED:' || c.claim_id,
      case when c.claim_status = 'COMPLETED' then 'BATCH_COLLECTED' else 'CLAIM_ENDED' end,
      c.closed_at,
      case when c.claim_status = 'COMPLETED' then 'NGO reported batch collected' else 'Claim ended' end,
      case when c.claim_status = 'COMPLETED'
        then format('%s reported collecting the %s batch', c.ngo, coalesce(c.category_name, ''))
        else format('%s''s claim %s; the batch is open to NGOs again', c.ngo,
          lower(c.claim_status)) end,
      null, c.batch_id, false
    from claims c
    where c.closed_at is not null
      and c.claim_status in ('COMPLETED','RELEASED','EXPIRED','CANCELLED')
    union all
    select 'CASE:' || rc.case_id, 'HANDOVER_REVIEW', rc.opened_at,
      'Handover needs confirmation',
      format('Confirm whether %s collected the %s batch', c.ngo, coalesce(c.category_name, '')),
      null, c.batch_id, rc.case_status = 'OPEN'
    from public.claim_reconciliation_cases rc join claims c using (claim_id)
    union all
    select 'ACK_REQUEST:' || k.claim_id, 'HANDOVER_CONFIRMATION_REQUESTED', k.completed_at,
      'Confirm batch handover',
      format('%s reported collecting %s. Please confirm by %s.', k.ngo_name, k.reference,
        handover_private.myt(k.deadline)),
      null, k.batch_id, k.status = 'AWAITING_CONFIRMATION'
    from handover_private.subjects() k
    where k.counterpart_role = 'HUB_ADMIN' and k.hub_id = p_hub
      and k.status in ('AWAITING_CONFIRMATION','CONFIRMED','DISPUTED','UNACKNOWLEDGED')
    union all
    select 'ACK_RESPONSE:' || k.claim_id, 'HANDOVER_DISPUTE_RESPONSE', k.ngo_responded_at,
      'NGO responded to your dispute',
      case when k.ngo_collected
        then format('%s states it collected %s. Both statements stay on record.', k.ngo_name, k.reference)
        else format('%s confirmed it did not collect %s.', k.ngo_name, k.reference) end,
      null, k.batch_id, false
    from handover_private.subjects() k
    where k.counterpart_role = 'HUB_ADMIN' and k.hub_id = p_hub and k.ngo_responded_at is not null
    union all
    select 'ACK_UNACKNOWLEDGED:' || k.claim_id, 'HANDOVER_UNACKNOWLEDGED', k.deadline,
      'Handover not confirmed',
      format('No confirmation was recorded for %s within 24 hours.', k.reference),
      null, k.batch_id, false
    from handover_private.subjects() k
    where k.counterpart_role = 'HUB_ADMIN' and k.hub_id = p_hub and k.status = 'UNACKNOWLEDGED'
  )
  select ev.k, ev.t, ev.at, ev.ti, ev.msg, ev.did, ev.bid, ev.act
  from ev
  where ev.at is not null and ev.at > v_since and ev.at <= statement_timestamp() + interval '1 minute'
  order by ev.at desc, ev.k
  limit greatest(1, least(coalesce(p_limit, 50), 200));
end $$;


--
-- Name: get_my_hub_admin_status(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_admin_status() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_result jsonb;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select jsonb_build_object('verified', p.verified_at is not null,
      'verified_at', p.verified_at, 'contact_phone', u.phone_number,
      'hub_address', p.hub_address, 'latitude', p.latitude, 'longitude', p.longitude)
    into v_result
  from public.hub_admin_profiles p
  join public.user_profiles u on u.user_id = p.user_id
  where p.user_id = auth.uid();
  if v_result is null then raise exception 'HUB_ADMIN_ONLY'; end if;
  return v_result;
end $$;


--
-- Name: get_my_hub_batches_dashboard(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_batches_dashboard(p_hub uuid) RETURNS TABLE(batch_id uuid, batch_status text, batch_weight_kg numeric, batch_donation_count integer, category_name text, published_at timestamp with time zone, primary_image_path text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null or not exists(select 1 from public.community_hubs
    where hub_id=p_hub and admin_user_id=auth.uid()) then raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN'; end if;
  return query
  select b.batch_id,b.batch_status,b.batch_weight_kg,b.batch_donation_count,c.category_name,
    b.published_at,coalesce(bi.storage_path,member_img.storage_path)
  from public.hub_batches b
  left join public.donation_categories c on c.category_id=b.batch_category_id
  left join lateral(select i.storage_path from public.hub_batch_images i
    where i.batch_id=b.batch_id and i.is_primary limit 1) bi on true
  left join lateral(select i.storage_path from public.hub_batch_members m
    join public.donations d using(donation_id)
    join public.donation_images i on i.donation_id=d.donation_id and i.display_order=1
    where m.batch_id=b.batch_id and m.membership_status='ACTIVE'
    order by d.created_at,d.donation_id limit 1) member_img on true
  where b.hub_id=p_hub and b.batch_status<>'DRAFT' order by b.created_at desc;
end;
$$;


--
-- Name: get_my_hub_donation_detail(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_donation_detail(p_hub uuid, p_donation uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_result jsonb; v_res public.hub_reservations%rowtype;
  v_receipt public.hub_receipts%rowtype; v_status text;
begin
  perform public.geolock_assert_my_hub(p_hub);
  select * into v_res from public.hub_reservations r
  where r.hub_id = p_hub and r.donation_id = p_donation
  order by r.reserved_at desc, r.reservation_id desc limit 1;
  select * into v_receipt from public.hub_receipts hr
  where hr.hub_id = p_hub and hr.donation_id = p_donation;
  if v_res.reservation_id is null and v_receipt.receipt_id is null then
    raise exception 'DONATION_NOT_AT_THIS_HUB';
  end if;
  v_status := public.geolock_hub_dropoff_status(v_res.reservation_status, v_res.expires_at,
    v_receipt.receipt_id is not null);
  select jsonb_build_object(
    'donation_id', d.donation_id, 'title', d.title, 'description', d.description,
    'donation_status', d.donation_status, 'total_weight_kg', d.total_weight_kg,
    'created_at', d.created_at,
    'donor_name', case when v_status = 'AWAITING' then up.full_name end,
    'items', coalesce((select jsonb_agg(jsonb_build_object(
        'item_name', i.item_name, 'description', i.description, 'category', c.category_name,
        'quantity', i.quantity, 'unit_label', i.unit_label, 'unit_weight_kg', i.unit_weight_kg,
        'item_condition', i.item_condition) order by i.created_at, i.item_id)
      from public.donation_items i join public.donation_categories c using (category_id)
      where i.donation_id = d.donation_id), '[]'::jsonb),
    'image_paths', coalesce((select jsonb_agg(i.storage_path order by i.display_order)
      from public.donation_images i where i.donation_id = d.donation_id), '[]'::jsonb),
    'reservation', case when v_res.reservation_id is null then null else jsonb_build_object(
      'reservation_id', v_res.reservation_id,
      'reference_code', public.geolock_hub_reference(v_res.reservation_id),
      'status', v_status, 'reserved_weight_kg', v_res.reserved_weight_kg,
      'reserved_at', v_res.reserved_at, 'expires_at', v_res.expires_at) end,
    'receipt', case when v_receipt.receipt_id is null then null else jsonb_build_object(
      'received_at', v_receipt.received_at, 'received_weight_kg', v_receipt.received_weight_kg,
      'received_by', (select p.full_name from public.user_profiles p
                       where p.user_id = v_receipt.received_by)) end,
    'inventory_status', hi.inventory_status,
    'waiting_minutes', case when hi.inventory_status = 'STORED' then
      (extract(epoch from (statement_timestamp() - v_receipt.received_at)) / 60)::integer end,
    'batch', (select jsonb_build_object('batch_id', b.batch_id, 'batch_status', b.batch_status,
        'listing_status', l.listing_status)
      from public.hub_batch_members m join public.hub_batches b using (batch_id)
      left join public.listings l on l.batch_id = b.batch_id
      where m.donation_id = d.donation_id and m.hub_id = p_hub
        and m.membership_status = 'ACTIVE' limit 1)
  ) into v_result
  from public.donations d
  left join public.user_profiles up on up.user_id = d.donor_user_id
  left join public.hub_inventory hi on hi.donation_id = d.donation_id and hi.hub_id = p_hub
  where d.donation_id = p_donation;
  return v_result;
end $$;


--
-- Name: get_my_hub_donation_items(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_donation_items(p_hub uuid, p_donation uuid) RETURNS TABLE(donation_id uuid, item_id uuid, item_position smallint, item_name text, category_name text, quantity integer, unit_label text, unit_weight_kg numeric, item_condition text, item_description text, photo_image_id uuid, photo_path text, photo_content_type text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
#variable_conflict use_column
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if public.get_my_hub_donation_detail(p_hub, p_donation) is null then
    raise exception 'DONATION_NOT_AT_THIS_HUB';
  end if;
  return query
  select i.donation_id, i.item_id, i.item_position, i.item_name, c.category_name, i.quantity,
         i.unit_label, i.unit_weight_kg, i.item_condition, i.description, img.image_id,
         case when public.can_read_geolock_donation_image(img.storage_path) then img.storage_path end,
         case when public.can_read_geolock_donation_image(img.storage_path) then img.content_type end
  from public.donation_items i
  join public.donation_categories c on c.category_id = i.category_id
  left join public.donation_images img on img.item_id = i.item_id
  where i.donation_id = p_donation
  order by i.item_position nulls last, i.created_at, i.item_id;
end;
$$;


--
-- Name: get_my_hub_dropoff(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_dropoff(p_donation uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_d public.donations%rowtype; v_res public.hub_reservations%rowtype;
  v_h public.community_hubs%rowtype; v_receipt public.hub_receipts%rowtype;
  v_can boolean := false; v_block text; v_status text; v_step text;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select * into v_d from public.donations d
  where d.donation_id = p_donation and d.donor_user_id = auth.uid();
  if not found then raise exception 'DONATION_NOT_FOUND_OR_FORBIDDEN'; end if;
  begin
    perform public.geolock_assert_donor_hub_choice(p_donation);
    v_can := true;
  exception when others then
    v_can := false; v_block := sqlerrm;
  end;
  select * into v_res from public.hub_reservations r where r.donation_id = p_donation
  order by r.reserved_at desc, r.reservation_id desc limit 1;
  if v_res.reservation_id is not null then
    select * into v_h from public.community_hubs h where h.hub_id = v_res.hub_id;
    select * into v_receipt from public.hub_receipts hr where hr.reservation_id = v_res.reservation_id;
    v_status := public.geolock_hub_dropoff_status(v_res.reservation_status, v_res.expires_at,
      v_receipt.receipt_id is not null);
  end if;
  v_step := case
    when v_d.collection_path is distinct from 'HUB_COLLECTION' then 'NOT_HUB'
    when v_d.donation_status = 'CANCELLED' then 'CANCELLED'
    when v_d.donation_status in ('COLLECTED') then 'DONE'
    when v_d.donation_status in ('BATCHED','CLAIMED','PICKUP_IN_PROGRESS') then 'IN_BATCH'
    when v_d.donation_status = 'AT_HUB' then 'AT_HUB'
    when v_status = 'AWAITING' then 'DROP_OFF'
    when v_can and v_res.reservation_id is not null then 'CHOOSE_AGAIN'
    when v_can then 'CHOOSE_HUB'
    else 'NOT_HUB' end;
  return jsonb_build_object(
    'donation_id', v_d.donation_id, 'title', v_d.title, 'donation_status', v_d.donation_status,
    'collection_path', v_d.collection_path, 'total_weight_kg', v_d.total_weight_kg,
    'can_choose_hub', v_can, 'choose_block_reason', v_block,
    'next_step', v_step,
    'reservation', case when v_res.reservation_id is null then null else jsonb_build_object(
      'reservation_id', v_res.reservation_id,
      'reference_code', public.geolock_hub_reference(v_res.reservation_id),
      'status', v_status, 'reserved_weight_kg', v_res.reserved_weight_kg,
      'reserved_at', v_res.reserved_at, 'expires_at', v_res.expires_at,
      'dropoff_date', ((v_res.expires_at - interval '1 second') at time zone 'Asia/Kuala_Lumpur')::date,
      'minutes_left', case when v_status = 'AWAITING' then
        ceil(extract(epoch from (v_res.expires_at - statement_timestamp())) / 60)::integer end,
      'received_at', v_receipt.received_at, 'received_weight_kg', v_receipt.received_weight_kg,
      'hub', jsonb_build_object('hub_id', v_h.hub_id, 'hub_name', v_h.hub_name,
        'address_text', v_h.address_text, 'latitude', v_h.latitude, 'longitude', v_h.longitude,
        'operating_hours', v_h.operating_hours)) end);
end $$;


--
-- Name: get_my_hub_dropoffs(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_dropoffs(p_hub uuid) RETURNS TABLE(reservation_id uuid, reference_code text, donation_id uuid, title text, donor_name text, reserved_weight_kg numeric, item_count integer, category_names text, primary_image_path text, reserved_at timestamp with time zone, expires_at timestamp with time zone, status text, minutes_left integer, received_at timestamp with time zone, received_weight_kg numeric)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
#variable_conflict use_column
begin
  perform public.geolock_assert_my_hub(p_hub);
  return query
  with rows as (
    select r.reservation_id, r.donation_id, r.reserved_weight_kg, r.reserved_at, r.expires_at,
      hr.received_at, hr.received_weight_kg,
      public.geolock_hub_dropoff_status(r.reservation_status, r.expires_at,
        hr.receipt_id is not null) as status
    from public.hub_reservations r
    left join public.hub_receipts hr on hr.reservation_id = r.reservation_id
    where r.hub_id = p_hub
      and (r.reservation_status = 'ACTIVE'
           or r.reserved_at > statement_timestamp() - interval '14 days')
  )
  select x.reservation_id, public.geolock_hub_reference(x.reservation_id), x.donation_id,
    d.title,
    case when x.status = 'AWAITING' then up.full_name end,
    x.reserved_weight_kg,
    (select count(*)::integer from public.donation_items i where i.donation_id = x.donation_id),
    (select string_agg(distinct c.category_name, ', ')
       from public.donation_items i join public.donation_categories c using (category_id)
      where i.donation_id = x.donation_id),
    (select i.storage_path from public.donation_images i
      where i.donation_id = x.donation_id order by i.display_order limit 1),
    x.reserved_at, x.expires_at, x.status,
    case when x.status = 'AWAITING'
      then ceil(extract(epoch from (x.expires_at - statement_timestamp())) / 60)::integer end,
    x.received_at, x.received_weight_kg
  from rows x
  join public.donations d on d.donation_id = x.donation_id
  left join public.user_profiles up on up.user_id = d.donor_user_id
  order by (x.status = 'AWAITING') desc,
    case when x.status = 'AWAITING' then x.expires_at end,
    x.reserved_at desc, x.reservation_id;
end $$;


--
-- Name: get_my_hub_inventory(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_inventory(p_hub uuid) RETURNS TABLE(donation_id uuid, title text, donation_status text, received_weight_kg numeric, inventory_status text, category_ids uuid[], category_name text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists(select 1 from public.community_hubs h
    where h.hub_id=p_hub and h.admin_user_id=auth.uid()) then
    raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN';
  end if;
  return query
  select d.donation_id,d.title,d.donation_status,hr.received_weight_kg,
    hi.inventory_status,array_agg(distinct di.category_id),
    case when count(distinct di.category_id)=1 then min(cat.category_name)
      else 'Mixed categories' end
  from public.hub_inventory hi
  join public.donations d using(donation_id)
  join public.hub_receipts hr using(donation_id)
  left join public.donation_items di using(donation_id)
  left join public.donation_categories cat using(category_id)
  where hi.hub_id=p_hub
  group by d.donation_id,hr.received_weight_kg,hi.inventory_status
  order by min(hr.received_at) desc;
end;
$$;


--
-- Name: get_my_hub_inventory_v2(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_inventory_v2(p_hub uuid) RETURNS TABLE(donation_id uuid, title text, donation_status text, inventory_status text, received_weight_kg numeric, received_at timestamp with time zone, waiting_minutes integer, category_ids uuid[], category_name text, single_category boolean, batch_id uuid, primary_image_path text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists (select 1 from public.community_hubs h
                 where h.hub_id = p_hub and h.admin_user_id = auth.uid()) then
    raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN';
  end if;
  return query
  select d.donation_id, d.title, d.donation_status, hi.inventory_status, hr.received_weight_kg,
    hr.received_at, (extract(epoch from (statement_timestamp() - hr.received_at)) / 60)::integer,
    array_agg(distinct di.category_id),
    case when count(distinct di.category_id) = 1 then min(cat.category_name) else 'Mixed categories' end,
    count(distinct di.category_id) = 1,
    (select m.batch_id from public.hub_batch_members m
      where m.donation_id = d.donation_id and m.membership_status = 'ACTIVE' limit 1),
    (select i.storage_path from public.donation_images i
      where i.donation_id = d.donation_id order by i.display_order limit 1)
  from public.hub_inventory hi
  join public.donations d using (donation_id)
  join public.hub_receipts hr using (donation_id)
  left join public.donation_items di using (donation_id)
  left join public.donation_categories cat using (category_id)
  where hi.hub_id = p_hub
  group by d.donation_id, d.title, d.donation_status, hi.inventory_status,
           hr.received_weight_kg, hr.received_at
  order by hr.received_at, d.donation_id;
end $$;


--
-- Name: get_my_hub_listings(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_listings(p_hub uuid) RETURNS TABLE(batch_id uuid, batch_status text, category_name text, batch_weight_kg numeric, batch_donation_count integer, published_at timestamp with time zone, cover_path text, listing_id uuid, listing_status text, claim_id uuid, claim_status text, claimed_at timestamp with time zone, ngo_name text, ngo_phone text, lease_expires_at timestamp with time zone, task_status text, collected_at timestamp with time zone, case_id uuid, case_status text, ended_claim_count integer, progress_stage text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
#variable_conflict use_column
begin
  perform public.geolock_assert_my_hub(p_hub);
  return query
  select b.batch_id, b.batch_status, cat.category_name, b.batch_weight_kg,
    b.batch_donation_count, b.published_at,
    coalesce((select i.storage_path from public.hub_batch_images i
               where i.batch_id = b.batch_id and i.is_primary limit 1),
             (select i.storage_path from public.hub_batch_members m
                join public.donation_images i on i.donation_id = m.donation_id
               where m.batch_id = b.batch_id and m.membership_status = 'ACTIVE'
               order by m.added_at, i.display_order limit 1)),
    l.listing_id, l.listing_status, c.claim_id, c.claim_status, c.claimed_at,
    n.ngo_name, case when c.claim_status = 'ACTIVE' then up.phone_number end,
    cl.expires_at, t.task_status,
    case when c.claim_status = 'COMPLETED' then c.closed_at end,
    rc.case_id, rc.case_status,
    (select count(*)::integer from public.donation_claims c2
      where c2.listing_id = l.listing_id and c2.claim_status in ('RELEASED','EXPIRED','CANCELLED')),
    case
      when b.batch_status = 'CANCELLED' or l.listing_status = 'CANCELLED' then 'CANCELLED'
      when rc.case_status in ('OPEN','MANUAL_REVIEW') then 'HANDOVER_REVIEW'
      when b.batch_status = 'COLLECTED' or c.claim_status = 'COMPLETED' then 'COLLECTED'
      when c.claim_status = 'ACTIVE' and t.task_status = 'DISPATCHED' then 'PICKUP_IN_PROGRESS'
      when c.claim_status = 'ACTIVE' then 'CLAIMED'
      else 'WAITING_FOR_NGO' end
  from public.hub_batches b
  left join public.donation_categories cat on cat.category_id = b.batch_category_id
  left join public.listings l on l.batch_id = b.batch_id and l.source_type = 'HUB_BATCH'
  left join lateral (select c1.* from public.donation_claims c1
    where c1.listing_id = l.listing_id
    order by c1.claimed_at desc, c1.claim_id desc limit 1) c on true
  left join public.ngo_profiles n on n.user_id = c.ngo_user_id
  left join public.user_profiles up on up.user_id = c.ngo_user_id
  left join public.claim_leases cl on cl.claim_id = c.claim_id
  left join public.pickup_tasks t on t.claim_id = c.claim_id
  left join public.claim_reconciliation_cases rc on rc.claim_id = c.claim_id
  where b.hub_id = p_hub and b.batch_status <> 'DRAFT'
  order by case when b.batch_status in ('COLLECTED','CANCELLED') then 1 else 0 end,
    b.published_at desc nulls last, b.batch_id;
end $$;


--
-- Name: get_my_hub_reservations(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_reservations(p_hub uuid) RETURNS TABLE(reservation_id uuid, donation_id uuid, title text, reserved_weight_kg numeric, status text, expires_at timestamp with time zone)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists(select 1 from public.community_hubs h
    where h.hub_id=p_hub and h.admin_user_id=auth.uid()) then
    raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN';
  end if;
  return query select r.reservation_id,r.donation_id,d.title,r.reserved_weight_kg,
    case when r.reservation_status='ACTIVE'
      and r.expires_at<=statement_timestamp() then 'EXPIRED'
      else r.reservation_status end,r.expires_at
  from public.hub_reservations r join public.donations d using(donation_id)
  where r.hub_id=p_hub order by r.reserved_at desc,r.reservation_id desc;
end;
$$;


--
-- Name: get_my_hub_service_rules(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hub_service_rules(p_hub uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_h public.community_hubs%rowtype;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  select * into v_h from public.community_hubs where hub_id = p_hub and admin_user_id = auth.uid();
  if not found then raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN'; end if;
  return jsonb_build_object(
    'hub_id', v_h.hub_id,
    'operating_hours', coalesce(v_h.operating_hours, '{}'::jsonb),
    'hours_set', public.geolock_valid_operating_hours(v_h.operating_hours),
    'categories', coalesce((select jsonb_agg(jsonb_build_object(
        'category_id', c.category_id, 'category_name', c.category_name,
        'accepted', exists (select 1 from public.hub_accepted_categories a
                            where a.hub_id = p_hub and a.category_id = c.category_id))
        order by c.category_name)
      from public.donation_categories c where c.active_flag), '[]'::jsonb),
    'ready', public.geolock_valid_operating_hours(v_h.operating_hours)
             and exists (select 1 from public.hub_accepted_categories a where a.hub_id = p_hub));
end $$;


--
-- Name: get_my_hubs(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_hubs() RETURNS TABLE(hub_id uuid, hub_name text, address_text text, latitude double precision, longitude double precision, capacity_kg numeric, active_flag boolean)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists(select 1 from public.hub_admin_profiles where user_id=auth.uid()) then
    raise exception 'HUB_ADMIN_ONLY';
  end if;
  return query select h.hub_id,h.hub_name,h.address_text,h.latitude,h.longitude,
    h.capacity_kg,h.active_flag from public.community_hubs h
  where h.admin_user_id=auth.uid() order by h.created_at desc;
end;
$$;


--
-- Name: get_my_mixed_route_close_receipt(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_mixed_route_close_receipt(p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE ngo uuid:=auth.uid(); r routing_private.mixed_route_closures%rowtype;
BEGIN
 IF ngo IS NULL OR p_request IS NULL THEN RAISE EXCEPTION 'AUTHENTICATION_AND_REQUEST_REQUIRED'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('mixed-route-close:'||ngo::text||':'||p_request::text,0));
 SELECT * INTO r FROM routing_private.mixed_route_closures WHERE ngo_id=ngo AND request_id=p_request;
 IF NOT FOUND THEN RETURN jsonb_build_object('found',false,'request_id',p_request); END IF;
 RETURN jsonb_build_object('found',true,'request_id',p_request,'route_id',r.route_id,'result',r.result);
END $$;


--
-- Name: get_my_ngo_eligibility_refresh_status(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_ngo_eligibility_refresh_status() RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_user uuid:=auth.uid(); v_generation bigint; v_status text;
begin
  if v_user is null then raise exception 'UNAUTHENTICATED'; end if;
  select location_generation into v_generation from public.ngo_profiles
   where user_id=v_user and active_flag and location_verified_at is not null;
  if not found then return 'LOCATION_REQUIRED'; end if;
  if v_generation=0 then return 'READY'; end if;
  if not exists(select 1 from public.ngo_eligibility_refresh_jobs j
    where j.ngo_user_id=v_user and j.location_generation=v_generation) then return 'FAILED'; end if;
  if exists(select 1 from public.ngo_eligibility_refresh_jobs j
    where j.ngo_user_id=v_user and j.location_generation=v_generation
      and (j.job_status in ('PENDING','PROCESSING')
        or (j.job_status='FAILED' and j.attempt_count<3))) then return 'PENDING'; end if;
  if exists(select 1 from public.ngo_eligibility_refresh_jobs j
    where j.ngo_user_id=v_user and j.location_generation=v_generation
      and (j.job_status='SUPERSEDED'
        or (j.job_status='FAILED' and j.attempt_count>=3))) then return 'FAILED'; end if;
  return 'READY';
end;
$$;


--
-- Name: get_my_profile(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_profile() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_user uuid := auth.uid();
  v_profile jsonb;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;

  SELECT jsonb_build_object(
    'user_id',u.user_id,
    'full_name',u.full_name,
    'phone_number',u.phone_number,
    'role',u.role,
    'created_at',u.created_at,
    'ngo_name',n.ngo_name,
    'operating_address',n.operating_address,
    'latitude',n.latitude,
    'longitude',n.longitude,
    'road_node_id',n.road_node_id,
    'location_verified_at',n.location_verified_at,
    'location_status',CASE
      WHEN u.role<>'NGO' THEN NULL
      WHEN n.user_id IS NULL OR n.location_verified_at IS NULL
        OR n.road_node_id IS NULL THEN 'SETUP_REQUIRED'
      ELSE 'VERIFIED'
    END,
    'ngo_location_setup_required',u.role='NGO' AND
      (n.user_id IS NULL OR n.location_verified_at IS NULL OR n.road_node_id IS NULL),
    'hub_admin',hadmin.user_id IS NOT NULL,
    'hub_id',hub.hub_id,
    'hub_name',hub.hub_name,
    'hub_address',hub.address_text,
    'hub_latitude',hub.latitude,
    'hub_longitude',hub.longitude,
    'hub_road_node_id',hub.road_node_id,
    'hub_capacity_kg',hub.capacity_kg,
    'hub_active',hub.active_flag,
    'hub_setup_required',u.role='HUB_ADMIN' AND
      (hub.hub_id IS NULL OR NOT hub.active_flag OR hub.road_node_id IS NULL),
    'onboarding_status',CASE
      WHEN u.role='DONOR' THEN 'COMPLETE'
      WHEN u.role='NGO' AND n.location_verified_at IS NOT NULL AND n.road_node_id IS NOT NULL THEN 'COMPLETE'
      WHEN u.role='NGO' THEN 'LOCATION_REQUIRED'
      WHEN u.role='HUB_ADMIN' AND hub.hub_id IS NOT NULL
        AND hub.active_flag AND hub.road_node_id IS NOT NULL THEN 'COMPLETE'
      ELSE 'HUB_REQUIRED'
    END
  ) INTO v_profile
  FROM public.user_profiles u
  LEFT JOIN public.ngo_profiles n ON n.user_id=u.user_id
  LEFT JOIN public.hub_admin_profiles hadmin ON hadmin.user_id=u.user_id
  LEFT JOIN LATERAL (
    SELECT h.hub_id,h.hub_name,h.address_text,h.latitude,h.longitude,
           h.road_node_id,h.capacity_kg,h.active_flag
    FROM public.community_hubs h
    WHERE h.admin_user_id=u.user_id
    ORDER BY h.active_flag DESC,h.created_at DESC,h.hub_id
    LIMIT 1
  ) hub ON true
  WHERE u.user_id=v_user;
  RETURN v_profile;
END;
$$;


--
-- Name: get_my_reconciliation_cases(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_reconciliation_cases() RETURNS TABLE(case_id uuid, claim_id uuid, listing_id uuid, donation_id uuid, source_type text, case_status text, opened_at timestamp with time zone)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_user uuid:=auth.uid(); v_role text;
begin
  if v_user is null then raise exception 'UNAUTHENTICATED'; end if;
  select p.role into v_role from public.user_profiles p where p.user_id=v_user;
  if v_role not in ('DONOR','NGO','HUB_ADMIN') then raise exception 'ROLE_REQUIRED'; end if;
  return query
  select rc.case_id,rc.claim_id,rc.listing_id,rc.donation_id,rc.source_type,rc.case_status,rc.opened_at
  from public.claim_reconciliation_cases rc
  join public.donation_claims c using(claim_id)
  join public.listings l on l.listing_id = c.listing_id and l.listing_id = rc.listing_id
  where rc.case_status in ('OPEN','MANUAL_REVIEW') and (
    (v_role='NGO' and c.ngo_user_id=v_user)
    or (v_role='DONOR' and l.source_type='DIRECT_DONATION' and exists(
      select 1 from public.donations d where d.donation_id=l.donation_id and d.donor_user_id=v_user))
    or (v_role='HUB_ADMIN' and l.source_type='HUB_BATCH' and exists(
      select 1 from public.hub_batches b join public.community_hubs h using(hub_id)
      where b.batch_id=l.batch_id and h.admin_user_id=v_user))
  ) order by rc.opened_at desc,rc.case_id;
end;
$$;


--
-- Name: get_my_route_candidate_status(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_route_candidate_status(p_candidate uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE ngo uuid := auth.uid(); c routing_private.candidates%rowtype; s routing_private.snapshots%rowtype;
  window_minutes numeric; valid_until timestamptz; now_ts timestamptz := clock_timestamp(); routes integer; bound uuid; dl jsonb; eff timestamptz;
BEGIN
  IF ngo IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  SELECT * INTO c FROM routing_private.candidates WHERE candidate_id = p_candidate;
  IF FOUND THEN SELECT * INTO s FROM routing_private.snapshots WHERE snapshot_id = c.snapshot_id; END IF;
  IF c.candidate_id IS NULL OR s.ngo_id IS DISTINCT FROM ngo THEN RAISE EXCEPTION 'CANDIDATE_NOT_FOUND'; END IF;
  window_minutes := coalesce((s.body -> 'policy' ->> 'candidate_validity_minutes')::numeric, 60);
  valid_until := s.cutoff + make_interval(secs => (window_minutes * 60)::double precision);
  routes := coalesce(jsonb_array_length(c.body -> 'plan' -> 'routes'), 0);
  SELECT b.route_id INTO bound FROM routing_private.bindings b WHERE b.candidate_id = p_candidate ORDER BY b.created_at LIMIT 1;
  dl := routing_private.candidate_deadline(p_candidate);
  eff := (dl ->> 'effective_deadline')::timestamptz;
  RETURN jsonb_build_object(
    'contract', 'geolock.routing-candidate-status.v1', 'ngo_id', ngo,
    'candidate_id', c.candidate_id, 'snapshot_id', s.snapshot_id,
    'attested', EXISTS (SELECT 1 FROM routing_private.validations v WHERE v.candidate_id = c.candidate_id AND v.candidate_digest = c.digest),
    'route_count', routes, 'single_route', routes = 1,
    'server_now', now_ts, 'snapshot_cutoff', s.cutoff, 'valid_until', valid_until,
    'validity_minutes', window_minutes, 'expired', now_ts > eff,
    'effective_deadline', eff, 'deadline_reason', dl -> 'deadline_reason', 'lease_policy', dl -> 'lease_policy',
    'validity_expired', now_ts > valid_until,
    'started_route_id', bound,
    'startable', bound IS NULL AND routes = 1 AND now_ts <= eff
      AND EXISTS (SELECT 1 FROM routing_private.validations v WHERE v.candidate_id = c.candidate_id AND v.candidate_digest = c.digest));
END
$$;


--
-- Name: get_my_route_resolution(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_route_resolution(p_route uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE c resolution_private.cases%rowtype;is_owner boolean;BEGIN
 PERFORM resolution_private.actor_key();
 SELECT * INTO c FROM resolution_private.cases WHERE route_id=p_route;
 IF NOT FOUND THEN
  IF NOT EXISTS(SELECT 1 FROM routing_private.bindings WHERE route_id=p_route AND ngo_id=auth.uid()) THEN RAISE EXCEPTION 'NOT_ROUTE_OWNER'; END IF;
  RETURN jsonb_build_object('contract','geolock.route-resolution.v1','route_id',p_route,'status','NOT_REPORTED','enabled',(SELECT enabled FROM resolution_private.config WHERE singleton))||coalesce(resolution_private.test_metadata(p_route),'{}');
 END IF;
 IF NOT resolution_private.allowed(c.case_id,auth.uid()) THEN RAISE EXCEPTION 'RESOLUTION_PARTICIPANT_ONLY'; END IF;
 is_owner:=auth.uid()=c.ngo_id;
 RETURN jsonb_build_object('contract','geolock.route-resolution.v1','route_id',p_route,'case_id',c.case_id,'version',c.version,'status',c.status,'enabled',(SELECT enabled FROM resolution_private.config WHERE singleton),
 'is_owner',is_owner,'vehicle_confirmed',CASE WHEN is_owner THEN resolution_private.latest(c.case_id,NULL,c.ngo_id)='VEHICLE_RETURNED_TO_NGO_CONTROL' END,
 'items',(SELECT coalesce(jsonb_agg(jsonb_build_object('task_id',i.task_id,'claim_id',i.claim_id,'initial_class',i.initial_class,'my_assertion',resolution_private.latest(c.case_id,i.task_id,auth.uid()),'ngo_assertion',resolution_private.latest(c.case_id,i.task_id,c.ngo_id),'source_assertion',resolution_private.latest(c.case_id,i.task_id,i.source_actor)) ORDER BY i.task_id),'[]') FROM resolution_private.items i WHERE i.case_id=c.case_id AND (is_owner OR i.source_actor=auth.uid())))||coalesce(resolution_private.test_metadata(p_route),'{}');
END $$;


--
-- Name: get_my_route_resolution_receipt(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_route_resolution_receipt(p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE actor text;r jsonb;BEGIN
 IF pg_has_role(session_user,'geolock_route_resolver','MEMBER') THEN actor:=resolution_private.operator_key(); ELSE actor:=resolution_private.actor_key(); END IF;
 IF p_request IS NULL THEN RAISE EXCEPTION 'REQUEST_REQUIRED'; END IF;
 SELECT result INTO r FROM resolution_private.requests WHERE actor_key=actor AND request_id=p_request;
 IF actor LIKE 'user:%' AND r->>'case_id' IS NOT NULL AND NOT resolution_private.allowed((r->>'case_id')::uuid,auth.uid()) THEN RAISE EXCEPTION 'RESOLUTION_PARTICIPANT_ONLY'; END IF;
 RETURN jsonb_build_object('outcome',CASE WHEN r IS NULL THEN 'NOT_FOUND' ELSE 'FOUND' END,'request_id',p_request,'result',r);
END $$;


--
-- Name: get_my_route_start_receipt(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_route_start_receipt(p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE ngo uuid := auth.uid(); prior routing_private.requests%rowtype;
BEGIN
  IF ngo IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.ngo_profiles n JOIN public.user_profiles u ON u.user_id = n.user_id AND u.role = n.role
                 WHERE n.user_id = ngo AND n.active_flag AND n.role = 'NGO') THEN
    RAISE EXCEPTION 'ACTIVE_NGO_PROFILE_REQUIRED';
  END IF;
  IF p_request IS NULL THEN RAISE EXCEPTION 'REQUEST_REQUIRED'; END IF;
  SELECT r.* INTO prior FROM routing_private.requests r
   WHERE r.ngo_id = ngo AND r.request_id = p_request AND r.operation = 'AUTHORIZE_START';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('contract', 'geolock.routing-authorize-start.v1', 'ngo_id', ngo,
                              'request_id', p_request, 'outcome', 'NOT_FOUND');
  END IF;
  RETURN jsonb_build_object('contract', 'geolock.routing-authorize-start.v1', 'ngo_id', ngo,
                            'request_id', p_request, 'outcome', 'FOUND', 'result', prior.result);
END
$$;


--
-- Name: get_my_routing_authorization_receipt(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_routing_authorization_receipt(p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    AS $$
DECLARE ngo uuid:=auth.uid(); prior routing_private.requests%rowtype;
BEGIN
 IF ngo IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
 -- Same identity/role/active conditions; receipt reads take no writer row locks.
 IF NOT EXISTS(SELECT 1 FROM public.ngo_profiles n JOIN public.user_profiles u
   ON u.user_id=n.user_id AND u.role=n.role
   WHERE n.user_id=ngo AND n.active_flag AND n.role='NGO')
 THEN RAISE EXCEPTION 'ACTIVE_NGO_PROFILE_REQUIRED'; END IF;
 IF p_request IS NULL THEN RAISE EXCEPTION 'REQUEST_REQUIRED'; END IF;
 SELECT r.* INTO prior FROM routing_private.requests r
 WHERE r.ngo_id=ngo AND r.request_id=p_request AND r.operation='AUTHORIZE';
 IF NOT FOUND THEN RETURN jsonb_build_object('contract','geolock.routing-auto-now.v1',
   'ngo_id',ngo,'request_id',p_request,'outcome','NOT_FOUND'); END IF;
 RETURN jsonb_build_object('contract','geolock.routing-auto-now.v1','ngo_id',ngo,
   'request_id',p_request,'outcome','FOUND','result',prior.result);
END;
$$;


--
-- Name: get_my_routing_overview(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_routing_overview() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE ngo uuid:=auth.uid(); pol routing_private.policies%rowtype; cut timestamptz:=statement_timestamp(); BEGIN
 IF ngo IS NULL OR NOT EXISTS(SELECT 1 FROM public.ngo_profiles n JOIN public.user_profiles u ON u.user_id=n.user_id AND u.role=n.role WHERE n.user_id=ngo AND n.role='NGO') THEN RAISE EXCEPTION 'NGO_PROFILE_REQUIRED'; END IF;
 SELECT * INTO pol FROM routing_private.policies ORDER BY created_at DESC,policy_id LIMIT 1;
 RETURN jsonb_build_object('contract','geolock.ngo-routing.v1','ngo_id',ngo,'server_now',cut,'policy_id',pol.policy_id,
 'pickup_time_rule',pol.body->>'pickup_time_rule',
 'authorization_enforced',EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.pickup_tasks'::regclass AND tgname='routing_task_authority' AND tgenabled='O'),
 'eligible_tasks',(SELECT coalesce(jsonb_agg(jsonb_build_object('task_id',t.task_id,'claim_id',t.claim_id,'load_kg',t.load_kg,
 'pickup_road_node_id',t.pickup_road_node_id,'task_status',t.task_status,'source_type',l.source_type,'title',d.title) ORDER BY t.created_at,t.task_id),'[]')
 FROM public.pickup_tasks t JOIN public.listings l USING(listing_id) LEFT JOIN public.donations d ON d.donation_id=l.donation_id
 WHERE t.ngo_user_id=ngo AND pol.policy_id IS NOT NULL AND routing_private.admissible(routing_private.observe_task(t.task_id),ngo,cut,pol.body)),
 'routes',(SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.created_at DESC),'[]') FROM
 (SELECT r.route_id,r.route_status,r.vehicle_id,r.total_distance_km,r.total_duration_min,b.created_at FROM routing_private.bindings b
 JOIN public.pickup_routes r USING(route_id) WHERE b.ngo_id=ngo AND r.ngo_user_id=ngo ORDER BY b.created_at DESC LIMIT 30) x));
END $$;


--
-- Name: get_route_resolution_for_operator(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_route_resolution_for_operator(p_case uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$ BEGIN
 PERFORM resolution_private.operator_key();
 RETURN (SELECT jsonb_build_object('case',to_jsonb(c),'items',(SELECT coalesce(jsonb_agg(to_jsonb(i)),'[]') FROM resolution_private.items i WHERE i.case_id=p_case),'evidence',(SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.version),'[]') FROM resolution_private.evidence e WHERE e.case_id=p_case),'incidents',(SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.created_at),'[]') FROM resolution_private.incidents e WHERE e.case_id=p_case)) FROM resolution_private.cases c WHERE c.case_id=p_case);
END $$;


--
-- Name: guard_batch_immutability(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.guard_batch_immutability() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_status text;
begin
 if tg_table_name='hub_batch_members' then
   select batch_status into v_status from public.hub_batches
   where batch_id=coalesce(new.batch_id,old.batch_id) for update;
   if v_status<>'DRAFT' then raise exception 'PUBLISHED_BATCH_IMMUTABLE'; end if;
   return case when tg_op='DELETE' then old else new end;
 end if;
 if tg_op='DELETE' then
   if old.batch_status<>'DRAFT' then raise exception 'PUBLISHED_BATCH_IMMUTABLE'; end if;
   return old;
 end if;
 if old.batch_status<>'DRAFT' then
   -- Only operational status changes are permitted after publishing.
   if row(new.hub_id,new.batch_category_id,new.batch_weight_kg,new.batch_donation_count,
          new.batch_version,new.created_by,new.published_at)
      is distinct from
      row(old.hub_id,old.batch_category_id,old.batch_weight_kg,old.batch_donation_count,
          old.batch_version,old.created_by,old.published_at) then
      raise exception 'PUBLISHED_BATCH_IMMUTABLE';
   end if;
 end if;
 return new;
end $$;


--
-- Name: guard_donation_items(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.guard_donation_items() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare v_donation uuid; v_status text; v_path text; v_weight numeric;
begin
  v_donation:=case when tg_op='DELETE' then old.donation_id else new.donation_id end;
  if tg_op='UPDATE' and new.donation_id<>old.donation_id then
    raise exception 'DONATION_ITEM_REPARENT_FORBIDDEN';
  end if;
  select donation_status,collection_path,total_weight_kg
    into v_status,v_path,v_weight
  from public.donations where donation_id=v_donation for update;
  if v_status is distinct from 'SUBMITTED'
     or v_path is not null or v_weight is not null then
    raise exception 'DONATION_ITEMS_FROZEN';
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;


--
-- Name: install_routing_policy(uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.install_routing_policy(p_request uuid, p_body jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE id uuid; old jsonb; BEGIN
 PERFORM routing_private.worker('geolock_graph_worker');
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-policy:'||p_request::text,0));
 SELECT policy_id,body INTO id,old FROM routing_private.policies WHERE request_id=p_request;
 IF FOUND THEN IF old IS DISTINCT FROM p_body THEN RAISE EXCEPTION 'REQUEST_CONFLICT'; END IF; RETURN id; END IF;
 IF p_request IS NULL OR p_body IS NULL OR jsonb_typeof(p_body->'mandatory') IS DISTINCT FROM 'boolean'
 OR NOT(p_body?'horizon_minutes' AND p_body?'dispatch_margin_minutes' AND p_body?'direct_service_minutes' AND p_body?'hub_service_minutes')
 OR NOT coalesce(((p_body->>'horizon_minutes')::numeric>0 AND (p_body->>'horizon_minutes')::numeric<=1440
 AND (p_body->>'dispatch_margin_minutes')::numeric>=0 AND (p_body->>'direct_service_minutes')::numeric>=0
 AND (p_body->>'hub_service_minutes')::numeric>=0 AND (p_body->>'horizon_minutes')::numeric<'Infinity'::numeric
 AND (p_body->>'dispatch_margin_minutes')::numeric<'Infinity'::numeric AND (p_body->>'direct_service_minutes')::numeric<'Infinity'::numeric
 AND (p_body->>'hub_service_minutes')::numeric<'Infinity'::numeric),false)
 OR jsonb_typeof(p_body->'solver') IS DISTINCT FROM 'object'
 OR jsonb_typeof(p_body->'execution') IS DISTINCT FROM 'object'
 THEN RAISE EXCEPTION 'EXPLICIT_ROUTING_POLICY_REQUIRED'; END IF;
 INSERT INTO routing_private.policies(request_id,body,digest) VALUES(p_request,p_body,routing_private.hash(p_body)) RETURNING policy_id INTO id;
 RETURN id;
END $$;


--
-- Name: list_my_route_resolution_cases(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.list_my_route_resolution_cases() RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$ BEGIN
 PERFORM resolution_private.actor_key();
 RETURN jsonb_build_object('contract','geolock.route-resolution.v1','cases',(SELECT coalesce(jsonb_agg(jsonb_build_object('case_id',c.case_id,'route_id',c.route_id,'status',c.status,'version',c.version) ORDER BY c.created_at DESC),'[]') FROM resolution_private.cases c WHERE resolution_private.allowed(c.case_id,auth.uid())));
END $$;


--
-- Name: list_my_vehicles(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.list_my_vehicles() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE v_actor uuid:=fleet_private.require_ngo(); v_rows jsonb;
BEGIN
  SELECT coalesce(jsonb_agg((to_jsonb(v)-'registration_payload')||jsonb_build_object('eligible_for_planning',
    coalesce(v.active_flag AND v.available_for_planning AND n.location_verified_at IS NOT NULL
    AND v.depot_road_node_id=n.road_node_id AND EXISTS(SELECT 1 FROM public.road_network_nodes rn
      JOIN public.road_network_coverage c ON c.network_snapshot_id=rn.network_snapshot_id
      WHERE rn.osm_node_id=fleet_private.road_node_key(v.depot_road_node_id) AND rn.active_flag AND c.active_flag
      AND c.dataset_kind='OPERATIONAL' AND c.approved_at IS NOT NULL)
    AND NOT fleet_private.vehicle_has_hold(v.vehicle_id),false)) ORDER BY v.vehicle_id),'[]'::jsonb)
    INTO v_rows FROM public.vehicles v JOIN public.ngo_profiles n ON n.user_id=v.ngo_user_id WHERE v.ngo_user_id=v_actor;
  RETURN jsonb_build_object('vehicles',v_rows,'fleet_outcome',CASE WHEN EXISTS(
    SELECT 1 FROM jsonb_array_elements(v_rows) e WHERE (e->>'eligible_for_planning')::boolean)
    THEN 'AVAILABLE_VEHICLES' ELSE 'NO_FEASIBLE_PLAN' END,
    'reason',CASE WHEN jsonb_array_length(v_rows)=0 THEN 'NO_REGISTERED_VEHICLES' ELSE 'SEE_VEHICLE_ELIGIBILITY' END);
END $$;


--
-- Name: prevent_audit_mutation(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.prevent_audit_mutation() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
begin raise exception 'AUDIT_APPEND_ONLY'; end $$;


--
-- Name: prevent_role_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.prevent_role_change() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public', 'pg_temp'
    AS $$
begin
 if new.user_id is distinct from old.user_id or new.role is distinct from old.role then
   raise exception 'IMMUTABLE_ROLE';
 end if;
 return new;
end $$;


--
-- Name: preview_location_routing(double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.preview_location_routing(p_latitude double precision, p_longitude double precision) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare r record;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED'; end if;
  if p_latitude is null or p_longitude is null
     or p_latitude not between -90 and 90 or p_longitude not between -180 and 180 then
    raise exception 'INVALID_COORDINATES';
  end if;
  select * into r from public.geolock_resolve_road_node(p_latitude, p_longitude);
  return jsonb_build_object(
    'routable', r.node_id is not null,
    'snap_distance_m', round(r.snap_distance_m::numeric, 1),
    'max_snap_distance_m', 500,
    'reason_code', case when r.node_id is null then 'NO_DRIVABLE_NODE_WITHIN_500M' end);
end $$;


--
-- Name: process_listing_eligibility_refresh_jobs(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.process_listing_eligibility_refresh_jobs() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    SET statement_timeout TO '10min'
    AS $$
declare v_job public.listing_eligibility_refresh_jobs%rowtype;
  v_listing public.listings%rowtype; v_snapshot text; v_state text;
  v_ngos uuid[];
begin
  if session_user<>'postgres' then raise exception 'TRUSTED_CRON_ONLY'; end if;
  select * into v_job from public.listing_eligibility_refresh_jobs j
   where j.job_status in ('PENDING','FAILED') and j.attempt_count<3
   order by j.requested_at,j.job_id limit 1 for update skip locked;
  if not found then return jsonb_build_object('processed',false); end if;
  update public.listing_eligibility_refresh_jobs set job_status='PROCESSING',
    attempt_count=attempt_count+1,started_at=clock_timestamp(),last_error_code=null
   where job_id=v_job.job_id;
  begin
    select c.network_snapshot_id into v_snapshot from public.road_network_coverage c
     where c.active_flag and c.dataset_kind='OPERATIONAL' and c.approved_at is not null
       and c.max_snap_distance_m=500 for share;

    -- Same profile-before-listing order as claim_listing. FOR SHARE conflicts
    -- with NGO worker/location UPDATE locks (FOR KEY SHARE would NOT suffice).
    -- Capture all profiles, including incomplete ones; retry on phantom inserts.
    select coalesce(array_agg(locked.user_id),'{}'::uuid[]) into v_ngos from (
      select n.user_id from public.ngo_profiles n order by n.user_id for share
    ) locked;
    select * into v_listing from public.listings where listing_id=v_job.listing_id for update;
    if not found or v_listing.listing_status<>'AVAILABLE'
       or v_listing.eligibility_generation<>v_job.eligibility_generation
       or v_listing.pickup_road_node_id is distinct from v_job.expected_road_node_id then
      update public.listing_eligibility_refresh_jobs set job_status='SUPERSEDED',
        completed_at=clock_timestamp(),last_error_code='LISTING_CHANGED' where job_id=v_job.job_id;
      return jsonb_build_object('processed',true,'outcome','SUPERSEDED');
    end if;
    if v_snapshot is null or v_snapshot is distinct from v_job.expected_snapshot_id then
      raise exception 'ROAD_SNAPSHOT_CHANGED';
    end if;

    perform public.geolock_refresh_listing_road_eligibility(v_job.listing_id);
    -- A new profile might have entered the refresh statement without a row lock.
    -- Roll back this refresh and retry, rather than delete a concurrently valid
    -- result produced by that NGO's own worker or publish an unprotected result.
    if exists(select 1 from public.ngo_profiles n where not (n.user_id=any(v_ngos))) then
      raise exception 'NGO_SET_CHANGED_RETRY';
    end if;
    if exists(select 1 from public.ngo_listing_road_eligibility e
      join public.ngo_profiles n on n.user_id=e.ngo_user_id
      join public.coordination_config cfg on cfg.singleton
      where e.listing_id=v_job.listing_id and
        (e.network_snapshot_id is distinct from v_snapshot
         or e.listing_road_node_id is distinct from v_job.expected_road_node_id
         or e.ngo_road_node_id is distinct from n.road_node_id
         or e.geofence_radius_m is distinct from cfg.geofence_radius_m)) then
      raise exception 'REFRESH_RESULT_MISMATCH';
    end if;
    update public.listing_eligibility_refresh_jobs set job_status='COMPLETED',
      completed_at=clock_timestamp(),last_error_code=null where job_id=v_job.job_id;
    return jsonb_build_object('processed',true,'outcome','COMPLETED');
  exception when query_canceled then
    update public.listing_eligibility_refresh_jobs set job_status='FAILED',
      completed_at=clock_timestamp(),last_error_code='SQLSTATE_57014' where job_id=v_job.job_id;
    return jsonb_build_object('processed',true,'outcome','FAILED');
  when others then
    get stacked diagnostics v_state=returned_sqlstate;
    update public.listing_eligibility_refresh_jobs set job_status='FAILED',
      completed_at=clock_timestamp(),last_error_code='SQLSTATE_'||v_state where job_id=v_job.job_id;
    return jsonb_build_object('processed',true,'outcome','FAILED','sqlstate',v_state);
  end;
end;
$$;


--
-- Name: process_ngo_eligibility_refresh_jobs(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.process_ngo_eligibility_refresh_jobs() RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    SET statement_timeout TO '10min'
    AS $$
declare
  v_job public.ngo_eligibility_refresh_jobs%rowtype;
  v_ngo public.ngo_profiles%rowtype;
  v_active_snapshot text;
  v_sqlstate text;
begin
  if session_user <> 'postgres' then raise exception 'TRUSTED_CRON_ONLY'; end if;

  select * into v_job from public.ngo_eligibility_refresh_jobs j
   where j.job_status in ('PENDING','FAILED') and j.attempt_count<3
   order by j.requested_at desc,j.job_id desc
   limit 1 for update skip locked;
  if not found then return jsonb_build_object('processed',false); end if;

  update public.ngo_eligibility_refresh_jobs set job_status='PROCESSING',
    attempt_count=attempt_count+1,started_at=clock_timestamp(),last_error_code=null
   where job_id=v_job.job_id;

  begin
    select c.network_snapshot_id into v_active_snapshot
      from public.road_network_coverage c
     where c.active_flag and c.dataset_kind='OPERATIONAL'
       and c.approved_at is not null and c.max_snap_distance_m=500
     for share;

    select * into v_ngo from public.ngo_profiles n
     where n.user_id=v_job.ngo_user_id for update;
    if not found or not v_ngo.active_flag or v_ngo.location_verified_at is null then
      update public.ngo_eligibility_refresh_jobs set job_status='SUPERSEDED',
        completed_at=clock_timestamp(),last_error_code='NGO_LOCATION_NO_LONGER_ACTIVE'
       where job_id=v_job.job_id;
      return jsonb_build_object('processed',true,'outcome','SUPERSEDED');
    end if;

    if v_ngo.location_generation<>v_job.location_generation
       or v_ngo.road_node_id is distinct from v_job.expected_road_node_id then
      update public.ngo_eligibility_refresh_jobs set job_status='SUPERSEDED',
        completed_at=clock_timestamp(),last_error_code='LOCATION_GENERATION_CHANGED'
       where job_id=v_job.job_id;
      return jsonb_build_object('processed',true,'outcome','SUPERSEDED');
    end if;
    if v_active_snapshot is null or v_active_snapshot is distinct from v_job.expected_snapshot_id then
      update public.ngo_eligibility_refresh_jobs set job_status='FAILED',
        completed_at=clock_timestamp(),last_error_code='ROAD_SNAPSHOT_CHANGED'
       where job_id=v_job.job_id;
      return jsonb_build_object('processed',true,'outcome','FAILED','reason_code','ROAD_SNAPSHOT_CHANGED');
    end if;

    -- Existing refresh uses directed pgRouting distances and re-reads the NGO
    -- row and active snapshot while both are protected by transaction locks.
    perform public.geolock_refresh_ngo_road_eligibility(v_job.ngo_user_id);

    if exists(select 1 from public.ngo_listing_road_eligibility e
      join public.listings l on l.listing_id=e.listing_id
      where e.ngo_user_id=v_job.ngo_user_id
        and (e.network_snapshot_id<>v_job.expected_snapshot_id
          or e.ngo_road_node_id<>v_job.expected_road_node_id)
        and (l.listing_status='AVAILABLE' or exists(
          select 1 from public.donation_claims c where c.listing_id=l.listing_id
            and c.ngo_user_id=v_job.ngo_user_id
            and c.claim_status in ('ACTIVE','COMPLETED','RECONCILIATION_REQUIRED')))) then
      raise exception 'REFRESH_RESULT_SNAPSHOT_MISMATCH';
    end if;

    update public.ngo_eligibility_refresh_jobs set job_status='COMPLETED',
      completed_at=clock_timestamp(),last_error_code=null
     where job_id=v_job.job_id;
    return jsonb_build_object('processed',true,'outcome','COMPLETED',
      'location_generation',v_job.location_generation);
  exception when query_canceled then
    update public.ngo_eligibility_refresh_jobs set job_status='FAILED',
      completed_at=clock_timestamp(),last_error_code='SQLSTATE_57014'
     where job_id=v_job.job_id;
    return jsonb_build_object('processed',true,'outcome','FAILED','reason_code','SQLSTATE_57014',
      'attempt_count',v_job.attempt_count+1);
  when others then
    get stacked diagnostics v_sqlstate = returned_sqlstate;
    update public.ngo_eligibility_refresh_jobs set job_status='FAILED',
      completed_at=clock_timestamp(),last_error_code='SQLSTATE_'||v_sqlstate
     where job_id=v_job.job_id;
    return jsonb_build_object('processed',true,'outcome','FAILED','reason_code','SQLSTATE_'||v_sqlstate,
      'attempt_count',v_job.attempt_count+1);
  end;
end;
$$;


--
-- Name: publish_whole_donation_batch(uuid, uuid[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.publish_whole_donation_batch(p_hub uuid, p_donation_ids uuid[]) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare
  v_actor uuid:=auth.uid(); v_batch uuid; v_count integer; v_weight numeric;
  v_min integer; v_max integer; v_limit numeric; v_cat uuid; v_cat_count integer;
  v_h public.community_hubs%rowtype; v_d uuid;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  select * into v_h from public.community_hubs where hub_id=p_hub;
  if not found or v_h.admin_user_id is distinct from v_actor then
    raise exception 'NOT_HUB_ADMIN';
  end if;
  if not v_h.active_flag then raise exception 'HUB_INACTIVE'; end if;

  select batch_min_donations,batch_max_donations,batch_max_weight_kg
  into v_min,v_max,v_limit from public.coordination_config where singleton;
  select count(distinct x) into v_count from unnest(p_donation_ids) x;
  if v_count<>coalesce(array_length(p_donation_ids,1),0)
     or v_count<v_min or v_count>v_max then raise exception 'INVALID_BATCH_COUNT'; end if;

  -- All writers that can conflict on these donations acquire donation rows
  -- before hub rows. Stable UUID order prevents batch-vs-batch lock inversion.
  for v_d in select distinct unnest(p_donation_ids) order by 1 loop
    perform 1 from public.donations d
    where d.donation_id=v_d and d.donation_status='AT_HUB' for update;
    if not found then raise exception 'DONATION_NOT_STORED_AT_HUB'; end if;
  end loop;
  select * into v_h from public.community_hubs where hub_id=p_hub for update;
  if not found or v_h.admin_user_id is distinct from v_actor then
    raise exception 'NOT_HUB_ADMIN';
  end if;
  if not v_h.active_flag then raise exception 'HUB_INACTIVE'; end if;

  for v_d in select distinct unnest(p_donation_ids) order by 1 loop
    perform 1 from public.hub_inventory hi
    where hi.donation_id=v_d and hi.hub_id=p_hub
      and hi.inventory_status='STORED' for update;
    if not found then raise exception 'DONATION_NOT_STORED_AT_HUB'; end if;
    if exists(select 1 from public.hub_batch_members
      where donation_id=v_d and membership_status='ACTIVE') then
      raise exception 'DONATION_ALREADY_BATCHED';
    end if;
  end loop;

  select coalesce(sum(hr.received_weight_kg),0) into v_weight
  from public.hub_receipts hr where hr.donation_id=any(p_donation_ids);
  if v_weight>v_limit then raise exception 'BATCH_WEIGHT_EXCEEDED'; end if;
  select count(distinct di.category_id) into v_cat_count
  from public.donation_items di where di.donation_id=any(p_donation_ids);
  select di.category_id into v_cat from public.donation_items di
  where di.donation_id=any(p_donation_ids) limit 1;
  if v_cat_count<>1 then raise exception 'BATCH_CATEGORY_INCOMPATIBLE'; end if;

  insert into public.hub_batches(hub_id,batch_category_id,batch_weight_kg,
    batch_donation_count,created_by)
  values(p_hub,v_cat,v_weight,v_count,v_actor) returning batch_id into v_batch;
  insert into public.hub_batch_members(batch_id,hub_id,donation_id)
  select v_batch,p_hub,unnest(p_donation_ids);
  update public.hub_inventory set inventory_status='BATCHED'
  where donation_id=any(p_donation_ids);
  update public.donations set donation_status='BATCHED'
  where donation_id=any(p_donation_ids);
  update public.hub_batches set batch_status='PUBLISHED',published_at=clock_timestamp()
  where batch_id=v_batch;
  insert into public.listings(source_type,batch_id,listing_weight_kg,
    pickup_latitude,pickup_longitude,pickup_road_node_id)
  values('HUB_BATCH',v_batch,v_weight,v_h.latitude,v_h.longitude,v_h.road_node_id);
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,
    event_type,requested_state,resulting_state,outcome,details)
  values(v_actor,'HUB_ADMIN','BATCH',v_batch,'PUBLISH_BATCH','PUBLISHED',
    'PUBLISHED','SUCCESS',jsonb_build_object('count',v_count,'weight_kg',v_weight));
  return v_batch;
end;
$$;


--
-- Name: read_frozen_routing_graph(uuid, bigint, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.read_frozen_routing_graph(p_graph uuid, p_after_node bigint DEFAULT NULL::bigint, p_after_edge integer DEFAULT NULL::integer) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE g routing_private.graphs%rowtype; BEGIN
 PERFORM routing_private.worker('geolock_graph_worker');
 SELECT * INTO STRICT g FROM routing_private.graphs WHERE graph_id=p_graph;
 RETURN jsonb_build_object('graph',to_jsonb(g),
 'nodes',(SELECT coalesce(jsonb_agg(to_jsonb(n) ORDER BY osm_node_id),'[]') FROM
 (SELECT osm_node_id,network_snapshot_id,active_flag FROM public.road_network_nodes WHERE p_after_node IS NULL OR osm_node_id>p_after_node ORDER BY osm_node_id LIMIT 10000) n),
 'edges',(SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY edge_id),'[]') FROM
 (SELECT edge_id,source_node,target_node,road_km,travel_minutes FROM public.road_network_edges WHERE p_after_edge IS NULL OR edge_id>p_after_edge ORDER BY edge_id LIMIT 10000) e));
END $$;


--
-- Name: read_pending_routing_snapshot(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.read_pending_routing_snapshot(p_snapshot uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ BEGIN
 PERFORM routing_private.worker('geolock_planner');
 RETURN (SELECT to_jsonb(s) FROM routing_private.snapshots s WHERE snapshot_id=p_snapshot);
END $$;


--
-- Name: read_routing_snapshot_bundle(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.read_routing_snapshot_bundle(p_snapshot uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ BEGIN
 PERFORM routing_private.worker('geolock_planner');
 RETURN (SELECT jsonb_build_object('snapshot',to_jsonb(s),'matrix',to_jsonb(m)) FROM routing_private.snapshots s
 JOIN routing_private.matrices m USING(matrix_id) WHERE snapshot_id=p_snapshot AND sealed_at IS NOT NULL);
END $$;


--
-- Name: read_routing_work_item(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.read_routing_work_item(p_candidate uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ BEGIN
 PERFORM routing_private.worker('geolock_validator');
 RETURN (SELECT jsonb_build_object('candidate',to_jsonb(c),'snapshot',to_jsonb(s),'matrix',to_jsonb(m))
 FROM routing_private.candidates c JOIN routing_private.snapshots s USING(snapshot_id) JOIN routing_private.matrices m USING(matrix_id) WHERE c.candidate_id=p_candidate);
END $$;


--
-- Name: recover_expired_claims(integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.recover_expired_claims(p_limit integer DEFAULT 100) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    AS $$
declare
  v_rec record; v_c public.donation_claims%rowtype; v_le public.claim_leases%rowtype;
  v_l public.listings%rowtype; v_t public.pickup_tasks%rowtype;
  v_uncertain boolean; v_count integer:=0; v_did uuid; v_cfg text; v_route_id uuid; v_binding routing_private.bindings%rowtype;
begin
  if auth.role() is distinct from 'service_role' and session_user <> 'postgres' then
    raise exception 'TRUSTED_SCHEDULER_ONLY';
  end if;
  for v_rec in
    select c.claim_id,cl.lease_id,cl.expires_at from public.donation_claims c
    join public.claim_leases cl using(claim_id)
    where c.claim_status='ACTIVE' and cl.lease_status='ACTIVE' and cl.expires_at<=clock_timestamp()
    order by cl.expires_at,c.claim_id
    limit greatest(1,least(coalesce(p_limit,100),1000))
  loop
    -- Route execution locks route scope before claim/task rows. Lock the same
    -- scope before taking the claim lock so pickup and expiry cannot race.
    v_route_id:=NULL;
    SELECT i.route_id INTO v_route_id FROM routing_private.items i
      WHERE i.task_id=(SELECT t.task_id FROM public.pickup_tasks t WHERE t.claim_id=v_rec.claim_id)
        AND i.released_at IS NULL;
    IF v_route_id IS NOT NULL THEN
      v_binding:=routing_private.lock_route_for_recovery(v_route_id);
    END IF;
    SELECT c.* INTO v_c FROM public.donation_claims c
      WHERE c.claim_id=v_rec.claim_id FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN CONTINUE; END IF;
    select le.* into v_le from public.claim_leases le where le.lease_id=v_rec.lease_id for update;
    if v_c.claim_status<>'ACTIVE' or v_le.lease_status<>'ACTIVE'
       or v_le.expires_at>clock_timestamp() then continue; end if;
    select l.* into v_l from public.listings l where l.listing_id=v_c.listing_id for update;
    select t.* into v_t from public.pickup_tasks t where t.claim_id=v_c.claim_id for update;

    -- Unresolved custody evidence for this claim or listing fences reopening.
    v_uncertain := exists(select 1 from public.claim_reconciliation_cases rc
        where (rc.claim_id=v_c.claim_id or rc.listing_id=v_l.listing_id)
          and rc.case_status in ('OPEN','MANUAL_REVIEW'))
      or v_l.listing_id is null
      or v_t.task_id is null
      or v_l.listing_status<>'CLAIMED'
      or v_t.task_status NOT IN ('CONFIRMED','PLANNED')
      or exists(select 1 from routing_private.items i where i.task_id=v_t.task_id
        and (i.consumed_at IS NOT NULL OR i.collected_at IS NOT NULL OR i.released_at IS NOT NULL)
        -- Phase 2: a protected detachment is evidence the stop never started.
        and not routing_private.is_detached(i.route_id,i.task_id))
      or (exists(select 1 from public.active_task_route_assignments a where a.task_id=v_t.task_id)
        and not exists(select 1 from routing_private.items i where i.task_id=v_t.task_id
          and i.released_at IS NULL))
      or exists(select 1 from resolution_private.cases rc
        join routing_private.items i on i.route_id=rc.route_id
        where i.task_id=v_t.task_id and rc.status IN ('AWAITING_EVIDENCE','MANUAL_REVIEW'))
      or (v_l.source_type='DIRECT_DONATION' and exists(select 1 from public.donations d
        where d.donation_id=v_l.donation_id and d.donation_status in ('PICKUP_IN_PROGRESS','COLLECTED','DELIVERED')))
      or (v_l.source_type='HUB_BATCH' and exists(select 1 from public.hub_batch_members m
        join public.donations d using(donation_id) where m.batch_id=v_l.batch_id
        and m.membership_status='ACTIVE' and d.donation_status in ('PICKUP_IN_PROGRESS','COLLECTED','DELIVERED')));
    if v_l.source_type='DIRECT_DONATION' then
      v_uncertain:=v_uncertain or not exists(select 1 from public.donations d
        where d.donation_id=v_l.donation_id and d.donation_status='CLAIMED');
    elsif v_l.source_type='HUB_BATCH' then
      v_uncertain:=v_uncertain
        or not exists(select 1 from public.hub_batch_members m
          where m.batch_id=v_l.batch_id and m.membership_status='ACTIVE')
        or exists(select 1 from public.hub_batch_members m join public.donations d using(donation_id)
          where m.batch_id=v_l.batch_id and m.membership_status='ACTIVE'
            and d.donation_status<>'CLAIMED')
        or exists(select 1 from public.hub_batch_members m join public.hub_inventory hi using(donation_id)
          where m.batch_id=v_l.batch_id and m.membership_status='ACTIVE'
            and hi.inventory_status<>'BATCHED');
    end if;
    if v_l.listing_id is not null then
      v_uncertain:=not public.geolock_lock_listing_donations(v_l.listing_id,array['CLAIMED']) or v_uncertain;
    end if;
    -- Decide listing expiry only after acquiring the donation/batch lock set.
    -- An expired listing cannot be safely reopened; retain custody for reconciliation.
    -- A route assignment is not custody evidence. A route member is released
    -- only after an unstarted stop is safely detached from its immutable plan.
    -- Listing expiry controls whether the released listing is reopened; it does
    -- not change the authoritative pickup/custody state.
    IF NOT v_uncertain AND EXISTS(SELECT 1 FROM routing_private.items i
      WHERE i.task_id=v_t.task_id AND i.released_at IS NULL) THEN
      IF NOT routing_private.release_expired_unstarted_stop(
        v_c.claim_id,v_t.task_id,v_c.ngo_user_id,v_route_id) THEN v_uncertain:=true; END IF;
    END IF;
    IF v_uncertain THEN
      update public.claim_leases set lease_status='RECONCILIATION_REQUIRED' where lease_id=v_le.lease_id;
      update public.donation_claims set claim_status='RECONCILIATION_REQUIRED' where claim_id=v_c.claim_id;
      if v_l.listing_id is not null then
        insert into public.claim_reconciliation_cases(claim_id,listing_id,donation_id,source_type,case_status)
          values(v_c.claim_id,v_l.listing_id,v_l.donation_id,v_l.source_type,'OPEN')
          on conflict(claim_id) do nothing;
      end if;
    else
      update public.claim_leases set lease_status='RELEASED',closed_at=clock_timestamp(),release_reason='EXPIRED_SAFE_RELEASE'
        where lease_id=v_le.lease_id;
      update public.donation_claims set claim_status='RELEASED',closed_at=clock_timestamp(),close_reason='EXPIRED_SAFE_RELEASE'
        where claim_id=v_c.claim_id;
      update public.pickup_tasks set task_status='STALE' where task_id=v_t.task_id;
      IF EXISTS(SELECT 1 FROM routing_private.deferred_release_permits p
        WHERE p.task_id=v_t.task_id AND p.transaction_id=pg_current_xact_id()) THEN
        DELETE FROM public.active_task_route_assignments WHERE task_id=v_t.task_id;
        UPDATE routing_private.items SET release_xid=pg_current_xact_id(),released_at=clock_timestamp()
          WHERE task_id=v_t.task_id AND released_at IS NULL AND consumed_at IS NULL;
        UPDATE routing_private.deferred_stops SET status='RESOLVED_UNCOLLECTED',resolved_at=clock_timestamp()
          WHERE task_id=v_t.task_id AND status='DEFERRED';
      END IF;
      if v_l.listing_status='CLAIMED' THEN
        update public.listings set listing_status='AVAILABLE',listing_version=listing_version+1
          where listing_id=v_l.listing_id and listing_status='CLAIMED';
        perform public.geolock_transition_listing_donations(v_l.listing_id,'CLAIMED',
          case when v_l.source_type='DIRECT_DONATION' then 'AVAILABLE' else 'BATCHED' end,
          v_c.claim_id,NULL,'EXPIRED_SAFE_RELEASE');
      ELSE
        raise exception 'RECOVERY_LISTING_REOPEN_PRECONDITION_CHANGED';
      END IF;
    end if;
    select c.config_version into v_cfg from public.coordination_config c where c.singleton;
    insert into public.audit_events(actor_role,entity_type,entity_id,event_type,claim_id,lease_id,
      correlation_id,previous_state,requested_state,resulting_state,reason_code,outcome,
      software_version,configuration_version,details)
    values('SYSTEM','CLAIM',v_c.claim_id,'LEASE_RECOVERY',v_c.claim_id,v_le.lease_id,
      gen_random_uuid(),'ACTIVE',case when v_uncertain then 'RECONCILIATION_REQUIRED' else 'RELEASED' end,
      case when v_uncertain then 'RECONCILIATION_REQUIRED' else 'RELEASED' end,
      case when v_uncertain then 'HANDOVER_OR_AUTHORITATIVE_STATE_UNCERTAIN' else 'EXPIRED_SAFE_RELEASE' end,
      'SUCCESS','geolock-stage1-2026-10-19',v_cfg,
      jsonb_build_object('donation_id',v_l.donation_id,
        'listing_id',v_l.listing_id,'task_id',v_t.task_id));
    v_count:=v_count+1;
  end loop;
  return v_count;
end;
$$;


--
-- Name: FUNCTION recover_expired_claims(p_limit integer); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.recover_expired_claims(p_limit integer) IS 'Claim-scoped lease recovery. Unstarted managed stops are detached only when route feasibility and custody guards pass; uncertain custody stays reconciliation-required.';


--
-- Name: register_community_hub(text, text, double precision, double precision, numeric, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.register_community_hub(p_name text, p_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric, p_road_node text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_actor uuid:=auth.uid(); v_snapshot text; v_node text;
  v_distance double precision; v_resolved_snapshot text; v_hub uuid;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists(select 1 from public.hub_admin_profiles where user_id=v_actor) then
    raise exception 'HUB_ADMIN_ONLY';
  end if;
  if nullif(btrim(p_name),'') is null or nullif(btrim(p_address),'') is null then
    raise exception 'HUB_NAME_AND_ADDRESS_REQUIRED';
  end if;
  if p_capacity_kg not between 50 and 250 then raise exception 'CAPACITY_MUST_BE_50_TO_250_KG'; end if;
  if p_lat is null or p_lon is null or p_lat not between -90 and 90 or p_lon not between -180 and 180 then
    raise exception 'INVALID_HUB_COORDINATES';
  end if;
  select c.network_snapshot_id into v_snapshot from public.road_network_coverage c
   where c.active_flag and c.dataset_kind='OPERATIONAL' and c.approved_at is not null
     and c.max_snap_distance_m=500 for share;
  if v_snapshot is null then raise exception 'OPERATIONAL_ROAD_COVERAGE_UNAVAILABLE'; end if;
  select r.node_id,r.snap_distance_m,r.snapshot_id into v_node,v_distance,v_resolved_snapshot
    from public.geolock_resolve_road_node(p_lat,p_lon) r;
  if v_node is null or v_distance is null or v_distance<0 or v_distance>500
     or v_resolved_snapshot is distinct from v_snapshot then
    raise exception 'HUB_LOCATION_NOT_ROUTABLE';
  end if;
  insert into public.community_hubs(admin_user_id,hub_name,address_text,latitude,longitude,
    capacity_kg,road_node_id,active_flag)
  values(v_actor,btrim(p_name),btrim(p_address),p_lat,p_lon,p_capacity_kg,v_node,false)
  returning hub_id into v_hub;
  if not exists(select 1 from public.community_hubs h where h.hub_id=v_hub and h.road_node_id=v_node) then
    raise exception 'HUB_LOCATION_NODE_MISMATCH';
  end if;
  update public.community_hubs set active_flag=true where hub_id=v_hub and admin_user_id=v_actor;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,
    event_type,request_id,requested_state,resulting_state,reason_code,outcome,details)
  values(v_actor,'HUB_ADMIN','HUB',v_hub,'REGISTER_HUB',gen_random_uuid(),'PENDING_VALIDATION',
    'ACTIVE','SERVER_ROAD_NODE_VALIDATION','SUCCESS',
    jsonb_build_object('network_snapshot_id',v_snapshot,'road_node_id',v_node,
      'snap_distance_m',round(v_distance::numeric,1),'capacity_kg',p_capacity_kg));
  return v_hub;
end;
$$;


--
-- Name: register_my_hub(text, text, double precision, double precision, numeric, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.register_my_hub(p_hub_name text, p_hub_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric, p_contact_phone text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $_$
declare v_actor uuid := auth.uid(); v_phone text := public.geolock_normalise_phone(p_contact_phone);
  v_hub uuid;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  if not exists (select 1 from public.hub_admin_profiles where user_id = v_actor) then
    raise exception 'HUB_ADMIN_ONLY';
  end if;
  if v_phone is null or v_phone !~ '^\+?[0-9]{9,15}$' then
    raise exception 'INVALID_CONTACT_PHONE';
  end if;
  perform pg_advisory_xact_lock(hashtext('geolock.hub_registration'));
  if exists (select 1 from public.community_hubs h where h.admin_user_id = v_actor) then
    raise exception 'HUB_ADMIN_ALREADY_HAS_HUB';
  end if;
  if exists (select 1 from public.user_profiles u
             join public.hub_admin_profiles p on p.user_id = u.user_id
             where public.geolock_normalise_phone(u.phone_number) = v_phone
               and u.user_id <> v_actor) then
    raise exception 'CONTACT_PHONE_IN_USE';
  end if;
  perform public.geolock_assert_hub_spacing(null, p_lat, p_lon);
  v_hub := public.register_community_hub(p_hub_name, p_hub_address, p_lat, p_lon,
    p_capacity_kg, null);
  update public.user_profiles set phone_number = v_phone where user_id = v_actor;
  update public.hub_admin_profiles
     set hub_address = btrim(p_hub_address), latitude = p_lat, longitude = p_lon,
         verified_at = clock_timestamp()
   where user_id = v_actor;
  insert into public.audit_events(actor_user_id, actor_role, entity_type, entity_id, event_type,
    requested_state, resulting_state, outcome, details)
  values (v_actor, 'HUB_ADMIN', 'HUB', v_hub, 'HUB_ADMIN_VERIFIED', 'VERIFIED', 'VERIFIED',
    'SUCCESS', jsonb_build_object('checks', jsonb_build_array('ONE_HUB_PER_ACCOUNT',
      'UNIQUE_CONTACT_PHONE', 'HUB_SPACING_200M', 'ROAD_ACCESS_500M')));
  return jsonb_build_object('hub_id', v_hub, 'verified', true);
end $_$;


--
-- Name: register_my_vehicle(uuid, text, text, numeric, numeric, numeric, numeric, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.register_my_vehicle(p_request_id uuid, p_label text, p_vehicle_type text, p_capacity_kg numeric, p_fixed_cost_rm numeric, p_distance_cost_rm_per_km numeric, p_max_route_duration_min numeric, p_available boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE v_actor uuid:=fleet_private.require_ngo(); v public.vehicles%rowtype; v_payload jsonb; v_node text;
BEGIN
  IF p_request_id IS NULL OR p_available IS NULL THEN RAISE EXCEPTION 'REQUEST_AND_AVAILABILITY_REQUIRED'; END IF;
  PERFORM fleet_private.check_values(p_label,p_vehicle_type,p_capacity_kg,p_fixed_cost_rm,p_distance_cost_rm_per_km,p_max_route_duration_min);
  v_payload:=jsonb_build_array(btrim(p_label),btrim(p_vehicle_type),p_capacity_kg,p_fixed_cost_rm,p_distance_cost_rm_per_km,p_max_route_duration_min,p_available);
  -- Serializes retries for this owner/request, without trusting an owner parameter.
  PERFORM pg_advisory_xact_lock(hashtextextended(v_actor::text||':'||p_request_id::text,0));
  SELECT * INTO v FROM public.vehicles WHERE ngo_user_id=v_actor AND registration_request_id=p_request_id;
  IF FOUND THEN
    IF v.registration_payload IS DISTINCT FROM v_payload THEN RAISE EXCEPTION 'REGISTRATION_REQUEST_CONFLICT'; END IF;
    RETURN to_jsonb(v)-'registration_payload';
  END IF;
  v_node:=fleet_private.require_depot(v_actor);
  INSERT INTO public.vehicles(ngo_user_id,vehicle_label,vehicle_type,payload_capacity_kg,fixed_cost_rm,
    distance_cost_rm_per_km,max_route_duration_min,depot_road_node_id,available_for_planning,registration_request_id,registration_payload)
  VALUES(v_actor,btrim(p_label),btrim(p_vehicle_type),p_capacity_kg,p_fixed_cost_rm,p_distance_cost_rm_per_km,
    p_max_route_duration_min,v_node,p_available,p_request_id,v_payload) RETURNING * INTO v;
  RETURN to_jsonb(v)-'registration_payload';
END $$;


--
-- Name: register_role_profile(text, text, text, text, text, double precision, double precision, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.register_role_profile(p_full_name text, p_role text, p_phone text DEFAULT NULL::text, p_ngo_name text DEFAULT NULL::text, p_operating_address text DEFAULT NULL::text, p_latitude double precision DEFAULT NULL::double precision, p_longitude double precision DEFAULT NULL::double precision, p_road_node_id text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'pg_temp'
    AS $$
DECLARE
  v_user uuid := auth.uid();
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF p_role IS NULL OR p_role NOT IN ('DONOR','NGO','HUB_ADMIN') THEN
    RAISE EXCEPTION 'ROLE_NOT_SELF_SERVICE';
  END IF;
  IF nullif(btrim(p_full_name),'') IS NULL THEN RAISE EXCEPTION 'FULL_NAME_REQUIRED'; END IF;
  IF p_role='NGO' AND nullif(btrim(p_ngo_name),'') IS NULL THEN
    RAISE EXCEPTION 'NGO_NAME_REQUIRED';
  END IF;
  IF EXISTS(SELECT 1 FROM public.user_profiles u WHERE u.user_id=v_user) THEN
    RAISE EXCEPTION 'ROLE_ALREADY_REGISTERED';
  END IF;

  INSERT INTO public.user_profiles(user_id,full_name,phone_number,role)
  VALUES(v_user,btrim(p_full_name),nullif(btrim(p_phone),''),p_role);

  IF p_role='DONOR' THEN
    INSERT INTO public.donor_profiles(user_id) VALUES(v_user);
  ELSIF p_role='NGO' THEN
    -- As before, operating location is set after login through the protected
    -- set_ngo_operating_location RPC; legacy location arguments are ignored.
    INSERT INTO public.ngo_profiles(user_id,ngo_name)
    VALUES(v_user,btrim(p_ngo_name));
  ELSE
    INSERT INTO public.hub_admin_profiles(user_id) VALUES(v_user);
  END IF;

  INSERT INTO public.audit_events(
    actor_user_id,actor_role,entity_type,entity_id,event_type,
    requested_state,resulting_state,reason_code,outcome,details
  ) VALUES(
    v_user,p_role,'USER',v_user,'REGISTER_ROLE',p_role,p_role,
    CASE p_role WHEN 'NGO' THEN 'NGO_LOCATION_SETUP_REQUIRED'
                WHEN 'HUB_ADMIN' THEN 'HUB_SETUP_REQUIRED' END,
    'SUCCESS',jsonb_build_object('location_supplied_during_signup',false)
  );
  RETURN v_user;
END;
$$;


--
-- Name: register_route_test_provenance(uuid, text, uuid, uuid, uuid[], uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.register_route_test_provenance(p_run uuid, p_manifest text, p_ngo uuid, p_vehicle uuid, p_claims uuid[], p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $_$
DECLARE actor text:=resolution_private.operator_key(); payload jsonb:=jsonb_build_object('run',p_run,'manifest',p_manifest,'ngo',p_ngo,'vehicle',p_vehicle,'claims',p_claims); prior jsonb; BEGIN
 PERFORM resolution_private.require_enabled(); prior:=resolution_private.receipt(actor,p_request,'TEST_PROVENANCE',payload); IF prior IS NOT NULL THEN RETURN prior; END IF;
 IF p_run IS NULL OR p_manifest IS NULL OR p_manifest!~'^[0-9a-f]{64}$' OR cardinality(p_claims) IS NULL OR cardinality(p_claims)=0
 OR cardinality(p_claims)<>(SELECT count(DISTINCT x) FROM unnest(p_claims) x) OR array_position(p_claims,NULL) IS NOT NULL
 OR NOT EXISTS(SELECT 1 FROM public.vehicles WHERE vehicle_id=p_vehicle AND ngo_user_id=p_ngo)
 OR EXISTS(SELECT 1 FROM unnest(p_claims) x LEFT JOIN public.donation_claims c ON c.claim_id=x WHERE c.claim_id IS NULL OR c.ngo_user_id<>p_ngo)
 OR EXISTS(SELECT 1 FROM resolution_private.test_runs WHERE fixture_claim_ids && p_claims) THEN RAISE EXCEPTION 'INVALID_TEST_PROVENANCE_SCOPE'; END IF;
 INSERT INTO resolution_private.test_runs VALUES(p_run,'rcgyuwiidqvrgbxswhqj',p_manifest,p_ngo,p_vehicle,p_claims,clock_timestamp());
 RETURN resolution_private.save_receipt(actor,p_request,'TEST_PROVENANCE',payload,jsonb_build_object('run_id',p_run,'outcome','REGISTERED'));
END $_$;


--
-- Name: report_my_route_interruption(uuid, text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.report_my_route_interruption(p_route uuid, p_reason text, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE actor text:=resolution_private.actor_key(); payload jsonb:=jsonb_build_object('route',p_route,'reason',p_reason); prior jsonb;
 b routing_private.bindings%rowtype;c resolution_private.cases%rowtype;x record;counterpart uuid;source_role text;
BEGIN
 PERFORM resolution_private.require_enabled();
 IF NOT EXISTS(SELECT 1 FROM public.user_profiles WHERE user_id=auth.uid() AND role='NGO') THEN RAISE EXCEPTION 'NGO_ROLE_REQUIRED'; END IF;
 IF NOT EXISTS(SELECT 1 FROM routing_private.bindings WHERE route_id=p_route AND ngo_id=auth.uid()) THEN RAISE EXCEPTION 'NOT_ROUTE_OWNER'; END IF;
 prior:=resolution_private.receipt(actor,p_request,'REPORT',payload); IF prior IS NOT NULL THEN RETURN prior; END IF;
 b:=routing_private.lock_route(p_route,false);
 PERFORM resolution_private.assert_test_scope(p_route);
 IF p_reason IS NULL OR p_reason NOT IN('EXECUTION_BUDGET_EXCEEDED','VEHICLE_FAILURE','PICKUP_UNAVAILABLE','OTHER_REQUIRES_REVIEW') THEN RAISE EXCEPTION 'INTERRUPTION_REASON_REQUIRED'; END IF;
 IF b.started_at IS NULL OR b.closed_at IS NOT NULL OR (SELECT route_status FROM public.pickup_routes WHERE route_id=p_route)<>'IN_PROGRESS' THEN RAISE EXCEPTION 'STARTED_OPEN_ROUTE_REQUIRED'; END IF;
 SELECT * INTO c FROM resolution_private.cases WHERE route_id=p_route FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'NEW_ROUTE_INTERRUPTION_REPORTS_RETIRED'; END IF;
 IF false THEN
  INSERT INTO resolution_private.cases(route_id,ngo_id,status,reason,manifest_digest) VALUES(p_route,b.ngo_id,'AWAITING_EVIDENCE',p_reason,resolution_private.manifest(p_route)) RETURNING * INTO c;
  FOR x IN SELECT t.*,i.consumed_at,i.collected_at,l.source_type,l.donation_id,l.batch_id FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) JOIN public.listings l USING(listing_id) WHERE i.route_id=p_route ORDER BY i.ordinal LOOP
   SELECT CASE WHEN x.source_type='DIRECT_DONATION' THEN d.donor_user_id ELSE h.admin_user_id END INTO counterpart
   FROM public.listings l LEFT JOIN public.donations d ON d.donation_id=l.donation_id LEFT JOIN public.hub_batches hb ON hb.batch_id=l.batch_id LEFT JOIN public.community_hubs h ON h.hub_id=hb.hub_id WHERE l.listing_id=x.listing_id;
   source_role:=CASE WHEN x.source_type='DIRECT_DONATION' THEN 'DONOR' ELSE 'HUB_ADMIN' END;
   IF counterpart IS NULL OR counterpart=b.ngo_id OR NOT EXISTS(SELECT 1 FROM public.user_profiles WHERE user_id=counterpart AND role=source_role) THEN RAISE EXCEPTION 'SOURCE_PARTICIPANT_REQUIRED'; END IF;
   IF x.task_status='COLLECTED' AND x.collected_at IS NOT NULL THEN
    IF NOT EXISTS(SELECT 1 FROM public.donation_claims dc JOIN public.claim_leases le USING(claim_id) WHERE dc.claim_id=x.claim_id AND dc.claim_status='COMPLETED' AND le.lease_status='COMPLETED') THEN RAISE EXCEPTION 'COLLECTED_STATE_INCONSISTENT'; END IF;
   ELSE
    IF x.task_status NOT IN('PLANNED','DISPATCHED') OR (x.task_status='PLANNED' AND x.consumed_at IS NOT NULL) OR (x.task_status='DISPATCHED' AND x.consumed_at IS NULL) THEN RAISE EXCEPTION 'ITEM_CLASSIFICATION_INCONSISTENT'; END IF;
    IF NOT EXISTS(SELECT 1 FROM public.donation_claims dc JOIN public.claim_leases le USING(claim_id) WHERE dc.claim_id=x.claim_id AND dc.claim_status IN('ACTIVE','RECONCILIATION_REQUIRED') AND le.lease_status IN('ACTIVE','RECONCILIATION_REQUIRED')) THEN RAISE EXCEPTION 'CLAIM_RESOLUTION_STATE_MISMATCH'; END IF;
    UPDATE public.donation_claims SET claim_status='RECONCILIATION_REQUIRED' WHERE claim_id=x.claim_id;
    UPDATE public.claim_leases SET lease_status='RECONCILIATION_REQUIRED' WHERE claim_id=x.claim_id;
    IF NOT EXISTS(SELECT 1 FROM public.claim_reconciliation_cases WHERE claim_id=x.claim_id AND case_status IN('OPEN','MANUAL_REVIEW')) THEN
     INSERT INTO public.claim_reconciliation_cases(claim_id,listing_id,donation_id,source_type,case_status) VALUES(x.claim_id,x.listing_id,x.donation_id,x.source_type,'OPEN');
    END IF;
   END IF;
   INSERT INTO resolution_private.items VALUES(c.case_id,x.task_id,x.claim_id,counterpart,source_role,CASE WHEN x.collected_at IS NOT NULL THEN 'COLLECTED' WHEN x.consumed_at IS NOT NULL THEN 'DISPATCHED' ELSE 'NEVER_STARTED' END,routing_private.task_digest(routing_private.observe_task(x.task_id)));
  END LOOP;
  PERFORM resolution_private.audit(p_route,c.case_id,'ROUTE_INTERRUPTION_REPORTED',p_request,jsonb_build_object('reason',p_reason));
 END IF;
 RETURN resolution_private.save_receipt(actor,p_request,'REPORT',payload,jsonb_build_object('contract','geolock.route-resolution.v1','case_id',c.case_id,'route_id',p_route,'version',c.version,'status',c.status));
END $$;


--
-- Name: report_route_resolution_incident(uuid, uuid, text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.report_route_resolution_incident(p_case uuid, p_task uuid, p_assertion text, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE actor text:=resolution_private.actor_key();payload jsonb:=jsonb_build_object('case',p_case,'task',p_task,'assertion',p_assertion);prior jsonb;c resolution_private.cases%rowtype;incident uuid;
BEGIN
 PERFORM resolution_private.require_enabled();
 IF NOT resolution_private.allowed(p_case,auth.uid()) THEN RAISE EXCEPTION 'RESOLUTION_PARTICIPANT_ONLY'; END IF;
 prior:=resolution_private.receipt(actor,p_request,'INCIDENT',payload);IF prior IS NOT NULL THEN RETURN prior;END IF;
 SELECT * INTO STRICT c FROM resolution_private.cases WHERE case_id=p_case FOR SHARE;
 IF c.status<>'RESOLVED' OR c.resolved_at IS NULL THEN RAISE EXCEPTION 'TERMINAL_CASE_REQUIRED'; END IF;
 IF p_assertion IS NULL OR p_assertion NOT IN('NO_HANDOVER_SOURCE_RETAINS_GOODS','HANDOVER_TO_NGO_CONFIRMED','UNKNOWN_CUSTODY') THEN RAISE EXCEPTION 'CUSTODY_ASSERTION_REQUIRED'; END IF;
 IF p_task IS NULL OR NOT EXISTS(SELECT 1 FROM resolution_private.items i WHERE i.case_id=p_case AND i.task_id=p_task AND (c.ngo_id=auth.uid() OR i.source_actor=auth.uid())) THEN RAISE EXCEPTION 'ITEM_PARTICIPANT_ONLY'; END IF;
 INSERT INTO resolution_private.incidents(case_id,task_id,actor_id,assertion,case_version) VALUES(p_case,p_task,auth.uid(),p_assertion,c.version) RETURNING incident_id INTO incident;
 PERFORM resolution_private.audit(c.route_id,p_case,'ROUTE_RESOLUTION_INCIDENT_REPORTED',p_request,jsonb_build_object('incident_id',incident,'task_id',p_task,'assertion',p_assertion));
 RETURN resolution_private.save_receipt(actor,p_request,'INCIDENT',payload,jsonb_build_object('case_id',p_case,'incident_id',incident,'status','INCIDENT_RECORDED','route_id',c.route_id));
END $$;


--
-- Name: require_donation_photo_before_commit(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.require_donation_photo_before_commit() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
begin
  if not exists(select 1 from public.donation_images i where i.donation_id=new.donation_id) then
    raise exception 'DONATION_REQUIRES_AT_LEAST_ONE_PHOTO';
  end if;
  return null;
end;
$$;


--
-- Name: reserve_hub_capacity(uuid, uuid, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reserve_hub_capacity(p_donation uuid, p_hub uuid, p_dropoff_date date DEFAULT NULL::date) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare
  v_actor uuid:=auth.uid(); v_d public.donations%rowtype;
  v_h public.community_hubs%rowtype; v_old_hub uuid;
  v_latest public.hub_reservations%rowtype;
  v_used numeric; v_reserved numeric; v_res uuid; v_active_count integer;
  v_old public.hub_reservations%rowtype;
  v_today date := (clock_timestamp() at time zone 'Asia/Kuala_Lumpur')::date;
  v_day date; v_close timestamptz;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  v_day := coalesce(p_dropoff_date, v_today);
  if v_day < v_today or v_day > v_today + 6 then raise exception 'DROPOFF_DATE_OUT_OF_RANGE'; end if;
  select * into v_d from public.donations where donation_id=p_donation for update;
  if not found or v_d.donor_user_id is distinct from v_actor then
    raise exception 'NOT_DONOR_OWNER';
  end if;
  if v_d.collection_path<>'HUB_COLLECTION'
     or v_d.donation_status not in ('SUBMITTED','HUB_ASSIGNED') then
    raise exception 'DONATION_NOT_HUB_ELIGIBLE';
  end if;

  if v_d.donation_status='HUB_ASSIGNED' then
    select * into v_latest from public.hub_reservations
    where donation_id=p_donation
    order by reserved_at desc,reservation_id desc limit 1;
    select count(*) into v_active_count from public.hub_reservations
    where donation_id=p_donation and reservation_status='ACTIVE';
    if v_latest.reservation_id is null or exists(select 1 from public.hub_reservations r
        where r.donation_id=p_donation and r.reservation_status in ('RELEASED','CONSUMED'))
      or exists(select 1 from public.hub_reservations r where r.donation_id=p_donation
          and r.reservation_status='EXPIRED' and r.expires_at>clock_timestamp())
      or (select count(*) from public.hub_reservations r
          where r.donation_id=p_donation and r.reservation_status='ACTIVE')>1
      or (v_latest.reservation_status='EXPIRED' and v_active_count<>0)
      or not (v_latest.reservation_status='EXPIRED'
      or (v_latest.reservation_status='ACTIVE'
        and v_latest.expires_at<=clock_timestamp())) then
      raise exception 'HUB_RESERVATION_NOT_EXPIRED';
    end if;
  end if;

  select * into v_old from public.hub_reservations
  where donation_id=p_donation and reservation_status='ACTIVE'
  order by reserved_at desc limit 1;
  if found then v_old_hub:=v_old.hub_id; end if;
  if v_d.donation_status='HUB_ASSIGNED' and v_old.reservation_id is not null
     and v_old.expires_at>clock_timestamp() then
    raise exception 'HUB_RESERVATION_STILL_ACTIVE';
  end if;
  if exists(select 1 from public.hub_receipts where donation_id=p_donation)
     or exists(select 1 from public.hub_inventory where donation_id=p_donation)
     or exists(select 1 from public.hub_batch_members
       where donation_id=p_donation and membership_status='ACTIVE') then
    raise exception 'DONATION_HAS_PHYSICAL_CUSTODY';
  end if;

  -- Deterministic hub lock order protects cross-hub reassignment.
  perform 1 from public.community_hubs h
  where h.hub_id=p_hub or h.hub_id=v_old_hub
  order by h.hub_id for update;
  if v_old_hub is not null and not exists(
      select 1 from public.community_hubs where hub_id=v_old_hub) then
    raise exception 'OLD_RESERVATION_HUB_MISSING';
  end if;
  select * into v_h from public.community_hubs where hub_id=p_hub;
  if not found or not v_h.active_flag then raise exception 'HUB_INACTIVE'; end if;

  if v_old.reservation_id is not null then
    select * into v_old from public.hub_reservations
    where reservation_id=v_old.reservation_id for update;
    if not found or v_old.donation_id is distinct from p_donation
        or v_old.hub_id is distinct from v_old_hub then
      raise exception 'OLD_RESERVATION_CHANGED';
    end if;
    if v_old.reservation_status='ACTIVE' then
      if v_old.expires_at>clock_timestamp() then
        raise exception 'HUB_RESERVATION_STILL_ACTIVE';
      end if;
      update public.hub_reservations set reservation_status='EXPIRED'
      where reservation_id=v_old.reservation_id and reservation_status='ACTIVE';
      insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,
        event_type,previous_state,requested_state,resulting_state,reason_code,
        outcome,correlation_id,details,configuration_version)
      select v_actor,'DONOR','HUB_RESERVATION',v_old.reservation_id,
        'EXPIRE_HUB_RESERVATION','ACTIVE','EXPIRED','EXPIRED','RESERVATION_TIMEOUT',
        'SUCCESS',v_old.reservation_id,
        jsonb_build_object('donation_id',p_donation,'hub_id',v_old.hub_id),c.config_version
      from public.coordination_config c where c.singleton;
    end if;
  end if;

  if not exists(select 1 from public.donation_items where donation_id=p_donation)
    then raise exception 'EMPTY_DONATION'; end if;
  if exists(select 1 from public.donation_items di where di.donation_id=p_donation
    and not exists(select 1 from public.hub_accepted_categories a
      where a.hub_id=p_hub and a.category_id=di.category_id)) then
    raise exception 'CATEGORY_NOT_ACCEPTED';
  end if;

  -- Opening hours on the drop-off day.
  if not public.geolock_valid_operating_hours(v_h.operating_hours) then
    raise exception 'HUB_HOURS_NOT_SET';
  end if;
  v_close := public.geolock_hub_last_close(v_h.operating_hours, v_day);
  if v_close is null or public.geolock_hub_open_minutes(v_h.operating_hours,
       greatest(clock_timestamp(), v_day::timestamp at time zone 'Asia/Kuala_Lumpur'), v_close)
     < public.geolock_min_handover_minutes() then
    raise exception 'HUB_CLOSED_ON_DROPOFF_DAY';
  end if;

  select coalesce(sum(hr.received_weight_kg),0) into v_used
  from public.hub_inventory hi join public.hub_receipts hr using(donation_id)
  where hi.hub_id=p_hub
    and hi.inventory_status in ('STORED','BATCHED','RECONCILIATION_REQUIRED');
  select coalesce(sum(r.reserved_weight_kg),0) into v_reserved
  from public.hub_reservations r
  where r.hub_id=p_hub and r.reservation_status='ACTIVE'
    and r.expires_at>clock_timestamp()
    and not exists(select 1 from public.hub_receipts hr
      where hr.reservation_id=r.reservation_id);
  if v_used+v_reserved+v_d.total_weight_kg>v_h.capacity_kg then
    raise exception 'HUB_CAPACITY_EXCEEDED';
  end if;
  insert into public.hub_reservations(donation_id,hub_id,reserved_weight_kg,expires_at)
  values(p_donation,p_hub,v_d.total_weight_kg,v_close) returning reservation_id into v_res;
  if v_d.donation_status='SUBMITTED' then
    update public.donations set donation_status='HUB_ASSIGNED'
    where donation_id=p_donation;
  end if;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,
    event_type,previous_state,requested_state,resulting_state,outcome,details,
    correlation_id,configuration_version)
  select v_actor,'DONOR','DONATION',p_donation,'RESERVE_HUB',v_d.donation_status,
    'HUB_ASSIGNED','HUB_ASSIGNED','SUCCESS',
    jsonb_build_object('hub_id',p_hub,'reservation_id',v_res,'dropoff_date',v_day,
      'supersedes_reservation_id',v_old.reservation_id),v_res,c.config_version
  from public.coordination_config c where c.singleton;
  return v_res;
end;
$$;


--
-- Name: resolve_my_claim_reconciliation(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.resolve_my_claim_reconciliation(p_claim uuid, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE actor text:='user:'||auth.uid(); payload jsonb:=jsonb_build_object('claim',p_claim); prior jsonb; result jsonb;
BEGIN
 IF NOT routing_private.reconciliation_participant(p_claim) THEN RAISE EXCEPTION 'RECONCILIATION_PARTICIPANT_ONLY'; END IF;
 prior:=resolution_private.receipt(actor,p_request,'CLAIM_RESOLVE',payload); IF prior IS NOT NULL THEN RETURN prior; END IF;
 PERFORM routing_private.lock_reconciliation_scope(p_claim);
 result:=routing_private.coord_decide(p_claim,p_request);
 RETURN resolution_private.save_receipt(actor,p_request,'CLAIM_RESOLVE',payload,result);
END $$;


--
-- Name: review_my_claim_reconciliation(uuid, text, bigint, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.review_my_claim_reconciliation(p_claim uuid, p_action text, p_expected_version bigint, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE actor text:='user:'||auth.uid(); payload jsonb:=jsonb_build_object('claim',p_claim,'action',p_action,'version',p_expected_version); prior jsonb; result jsonb; rc public.claim_reconciliation_cases%rowtype; v jsonb;
BEGIN
 IF NOT routing_private.reconciliation_participant(p_claim) THEN RAISE EXCEPTION 'RECONCILIATION_PARTICIPANT_ONLY'; END IF;
 prior:=resolution_private.receipt(actor,p_request,'CLAIM_REVIEW',payload); IF prior IS NOT NULL THEN RETURN prior; END IF;
 PERFORM routing_private.lock_reconciliation_scope(p_claim);
 SELECT * INTO STRICT rc FROM public.claim_reconciliation_cases WHERE claim_id=p_claim FOR UPDATE;
 IF rc.resolved_at IS NOT NULL OR rc.case_status NOT IN('OPEN','MANUAL_REVIEW') THEN RAISE EXCEPTION 'TERMINAL_EVIDENCE_IMMUTABLE'; END IF;
 IF rc.evidence_version IS DISTINCT FROM p_expected_version THEN RAISE EXCEPTION 'CASE_VERSION_STALE'; END IF;
 IF p_action='REQUEST' THEN
  v:=routing_private.coord_votes(p_claim);
  IF NOT routing_private.coord_can_review(p_claim) THEN RAISE EXCEPTION 'TWO_STATEMENTS_OR_CHANGED_REVIEW_CONTEXT_REQUIRED'; END IF;
  UPDATE public.claim_reconciliation_cases SET review_requested_by=auth.uid(),review_context=routing_private.coord_context(p_claim),evidence_version=evidence_version+1 WHERE case_id=rc.case_id;
 ELSIF p_action IN('ACCEPT','DECLINE') THEN
  IF rc.review_requested_by IS NULL OR rc.review_requested_by=auth.uid() THEN RAISE EXCEPTION 'COUNTERPART_ACCEPTANCE_REQUIRED'; END IF;
  IF p_action='ACCEPT' AND rc.review_context IS DISTINCT FROM routing_private.coord_context(p_claim) THEN RAISE EXCEPTION 'REVIEW_CONTEXT_CHANGED'; END IF;
  UPDATE public.claim_reconciliation_cases SET review_requested_by=NULL,evidence_version=evidence_version+1,
   evidence_round=evidence_round+CASE WHEN p_action='ACCEPT' THEN 1 ELSE 0 END,
   case_status=CASE WHEN p_action='ACCEPT' THEN 'OPEN' ELSE case_status END,
   resolution_reason=CASE WHEN p_action='ACCEPT' THEN 'JOINT_REVIEW_IN_PROGRESS' ELSE resolution_reason END WHERE case_id=rc.case_id;
 ELSE RAISE EXCEPTION 'INVALID_REVIEW_ACTION'; END IF;
 result:=jsonb_build_object('outcome','SUCCESS','claim_id',p_claim,'action',p_action);
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,request_id,claim_id,outcome,details)
 VALUES(auth.uid(),(SELECT role FROM public.user_profiles WHERE user_id=auth.uid()),'CLAIM',p_claim,'CLAIM_JOINT_REVIEW_'||p_action,p_request,p_claim,'SUCCESS',jsonb_build_object('prior_round',rc.evidence_round,'prior_version',rc.evidence_version));
 RETURN resolution_private.save_receipt(actor,p_request,'CLAIM_REVIEW',payload,result);
END $$;


--
-- Name: seal_routing_snapshot(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.seal_routing_snapshot(p_snapshot uuid, p_matrix uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE s routing_private.snapshots%rowtype; m routing_private.matrices%rowtype; node text; BEGIN
 PERFORM routing_private.worker('geolock_planner');
 SELECT * INTO STRICT s FROM routing_private.snapshots WHERE snapshot_id=p_snapshot FOR UPDATE;
 IF s.sealed_at IS NOT NULL THEN IF s.matrix_id IS DISTINCT FROM p_matrix THEN RAISE EXCEPTION 'SNAPSHOT_IMMUTABLE'; END IF; RETURN to_jsonb(s); END IF;
 SELECT * INTO STRICT m FROM routing_private.matrices WHERE matrix_id=p_matrix;
 IF NOT (m.body->'node_order' ? (s.body->'ngo'->>'road_node_id')) THEN RAISE EXCEPTION 'MISSING_DEPOT_NODE'; END IF;
 -- Excluded tasks need not have matrix nodes. The independent adapter and the
 -- protected publication checker require every actually admitted/served node.
 UPDATE routing_private.snapshots SET matrix_id=p_matrix,sealed_at=clock_timestamp() WHERE snapshot_id=p_snapshot RETURNING * INTO s;
 RETURN to_jsonb(s);
END $$;


--
-- Name: set_my_hub_service_rules(uuid, uuid[], jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_my_hub_service_rules(p_hub uuid, p_category_ids uuid[], p_operating_hours jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
declare v_actor uuid := auth.uid(); v_h public.community_hubs%rowtype; v_count integer;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  -- Same hub-row lock as reserve_hub_capacity, so a reservation never sees half an update.
  select * into v_h from public.community_hubs where hub_id = p_hub for update;
  if not found or v_h.admin_user_id is distinct from v_actor then
    raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN';
  end if;
  select count(distinct x) into v_count from unnest(coalesce(p_category_ids, '{}')) x;
  if v_count = 0 or v_count <> cardinality(p_category_ids) then
    raise exception 'ACCEPTED_CATEGORIES_REQUIRED';
  end if;
  if (select count(*) from public.donation_categories
      where category_id = any(p_category_ids) and active_flag) <> v_count then
    raise exception 'UNKNOWN_OR_INACTIVE_CATEGORY';
  end if;
  if not public.geolock_valid_operating_hours(p_operating_hours) then
    raise exception 'INVALID_OPERATING_HOURS';
  end if;
  -- Applies to future hub choices and reservations; existing reservations and stored
  -- donations are kept.
  update public.community_hubs set operating_hours = p_operating_hours where hub_id = p_hub;
  delete from public.hub_accepted_categories
   where hub_id = p_hub and category_id <> all(p_category_ids);
  insert into public.hub_accepted_categories(hub_id, category_id)
  select p_hub, x from unnest(p_category_ids) x on conflict do nothing;
  insert into public.audit_events(actor_user_id, actor_role, entity_type, entity_id, event_type,
    requested_state, resulting_state, outcome, details, configuration_version)
  select v_actor, 'HUB_ADMIN', 'HUB', p_hub, 'SET_HUB_SERVICE_RULES', 'ACTIVE', 'ACTIVE', 'SUCCESS',
    jsonb_build_object('accepted_category_ids', to_jsonb(p_category_ids),
                       'operating_hours', p_operating_hours,
                       'previous_operating_hours', v_h.operating_hours),
    c.config_version
  from public.coordination_config c where c.singleton;
  return public.get_my_hub_service_rules(p_hub);
end $$;


--
-- Name: set_my_vehicle_availability(uuid, bigint, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_my_vehicle_availability(p_vehicle_id uuid, p_expected_version bigint, p_available boolean) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE v_actor uuid:=fleet_private.require_ngo(); v public.vehicles%rowtype;
BEGIN
  SELECT * INTO v FROM public.vehicles WHERE vehicle_id=p_vehicle_id AND ngo_user_id=v_actor FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'VEHICLE_NOT_FOUND'; END IF;
  IF NOT v.active_flag THEN RAISE EXCEPTION 'VEHICLE_DEACTIVATED'; END IF;
  IF p_expected_version IS NULL OR v.vehicle_version<>p_expected_version THEN RAISE EXCEPTION 'VEHICLE_VERSION_CONFLICT'; END IF;
  IF p_available IS NULL THEN RAISE EXCEPTION 'AVAILABILITY_REQUIRED'; END IF;
  IF p_available THEN PERFORM fleet_private.require_depot(v_actor); END IF;
  UPDATE public.vehicles SET available_for_planning=p_available WHERE vehicle_id=v.vehicle_id RETURNING * INTO v;
  RETURN to_jsonb(v)-'registration_payload';
END $$;


--
-- Name: set_ngo_operating_location(text, double precision, double precision); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_ngo_operating_location(p_operating_address text, p_latitude double precision, p_longitude double precision) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare
  v_user uuid := auth.uid();
  v_ngo public.ngo_profiles%rowtype;
  v_snapshot text;
  v_node text;
  v_snap_distance double precision;
  v_resolved_snapshot text;
  v_generation bigint;
begin
  if v_user is null then raise exception 'UNAUTHENTICATED'; end if;
  if nullif(btrim(p_operating_address),'') is null
     or p_latitude is null or p_longitude is null
     or p_latitude not between -90 and 90
     or p_longitude not between -180 and 180 then
    raise exception 'INVALID_NGO_LOCATION';
  end if;

  -- Keep the approved snapshot fixed through validation, invalidation and enqueue.
  select c.network_snapshot_id into v_snapshot
    from public.road_network_coverage c
   where c.active_flag and c.dataset_kind='OPERATIONAL'
     and c.approved_at is not null and c.max_snap_distance_m=500
   for share;
  if v_snapshot is null then raise exception 'OPERATIONAL_ROAD_COVERAGE_UNAVAILABLE'; end if;

  select * into v_ngo from public.ngo_profiles n
   where n.user_id=v_user and n.active_flag for update;
  if not found then raise exception 'ACTIVE_NGO_PROFILE_REQUIRED'; end if;

  if exists(
    select 1 from public.donation_claims c
     where c.ngo_user_id=v_user and (
       c.claim_status in ('ACTIVE','RECONCILIATION_REQUIRED')
       or exists(select 1 from public.claim_leases le
                  where le.claim_id=c.claim_id
                    and le.lease_status in ('ACTIVE','RECONCILIATION_REQUIRED'))
       or not exists(select 1 from public.claim_leases le where le.claim_id=c.claim_id
          and ((c.claim_status='COMPLETED' and le.lease_status='COMPLETED')
            or (c.claim_status in ('RELEASED','EXPIRED','CANCELLED')
                and le.lease_status in ('RELEASED','EXPIRED'))))
     )
  ) then raise exception 'NGO_HAS_ACTIVE_OR_UNRESOLVED_CLAIMS'; end if;

  select r.node_id,r.snap_distance_m,r.snapshot_id
    into v_node,v_snap_distance,v_resolved_snapshot
    from public.geolock_resolve_road_node(p_latitude,p_longitude) r;
  if v_node is null or v_snap_distance is null or v_snap_distance < 0
     or v_snap_distance > 500 or v_resolved_snapshot is distinct from v_snapshot then
    raise exception 'NGO_LOCATION_NOT_ROUTABLE';
  end if;

  v_generation := v_ngo.location_generation + 1;
  update public.ngo_profiles set operating_address=btrim(p_operating_address),
    latitude=p_latitude,longitude=p_longitude,road_node_id=v_node,
    location_verified_at=clock_timestamp(),location_generation=v_generation
   where user_id=v_user;
  -- Existing trigger derives vehicle depots from the trusted NGO node.
  update public.vehicles set depot_road_node_id=null where ngo_user_id=v_user;

  -- Remove every prior result before committing the new location generation.
  delete from public.ngo_listing_road_eligibility where ngo_user_id=v_user;
  insert into public.ngo_eligibility_refresh_jobs(
    ngo_user_id,location_generation,expected_road_node_id,expected_snapshot_id)
  values(v_user,v_generation,v_node,v_snapshot);

  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,
    event_type,request_id,correlation_id,previous_state,requested_state,
    resulting_state,reason_code,outcome,details)
  values(v_user,'NGO','NGO',v_user,'SET_NGO_OPERATING_LOCATION',gen_random_uuid(),
    gen_random_uuid(),case when v_ngo.location_verified_at is null then 'INCOMPLETE' else 'VERIFIED' end,
    'VERIFIED','ELIGIBILITY_PENDING','SERVER_ROAD_NODE_VALIDATION','SUCCESS',
    jsonb_build_object('network_snapshot_id',v_snapshot,'road_node_id',v_node,
      'snap_distance_m',round(v_snap_distance::numeric,1),
      'location_generation',v_generation));

  return jsonb_build_object('location_status','VERIFIED','eligibility_status','PENDING',
    'road_node_id',v_node,'snap_distance_m',round(v_snap_distance::numeric,1),
    'network_snapshot_id',v_snapshot,'location_generation',v_generation);
end;
$$;


--
-- Name: start_pickup(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.start_pickup(p_claim uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE tid uuid; rid uuid; b routing_private.bindings%rowtype; BEGIN
 SELECT t.task_id,i.route_id INTO tid,rid FROM public.pickup_tasks t JOIN routing_private.items i USING(task_id)
 WHERE t.claim_id=p_claim AND i.released_at IS NULL;
 IF rid IS NULL THEN RAISE EXCEPTION 'DATABASE_DISPATCH_AUTHORIZATION_REQUIRED'; END IF;
 b:=routing_private.lock_route(rid);
 PERFORM routing_private.check_remaining(rid,tid,clock_timestamp());
 UPDATE routing_private.items SET dispatch_xid=pg_current_xact_id(),consumed_at=clock_timestamp() WHERE route_id=rid AND task_id=tid AND consumed_at IS NULL;
 IF NOT FOUND THEN RAISE EXCEPTION 'DISPATCH_ALREADY_CONSUMED'; END IF;
 UPDATE routing_private.bindings SET started_at=coalesce(started_at,clock_timestamp()) WHERE route_id=rid;
 UPDATE public.pickup_routes SET route_status='IN_PROGRESS' WHERE route_id=rid;
 PERFORM routing_private.legacy_start_pickup(p_claim);
END $$;


--
-- Name: store_routing_matrix(uuid, uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.store_routing_matrix(p_request uuid, p_graph uuid, p_body jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE id uuid; old routing_private.matrices%rowtype; g routing_private.graphs%rowtype;
 n integer; i integer; j integer; node text; status text; d numeric; t numeric; BEGIN
 PERFORM routing_private.worker('geolock_graph_worker');
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-matrix:'||p_request::text,0));
 SELECT * INTO old FROM routing_private.matrices WHERE request_id=p_request;
 IF FOUND THEN IF old.graph_id IS DISTINCT FROM p_graph OR old.body IS DISTINCT FROM p_body THEN RAISE EXCEPTION 'REQUEST_CONFLICT'; END IF; RETURN old.matrix_id; END IF;
 SELECT * INTO STRICT g FROM routing_private.graphs WHERE graph_id=p_graph;
 n:=jsonb_array_length(p_body->'node_order');
 IF p_request IS NULL OR n IS NULL OR n NOT BETWEEN 1 AND 100 OR p_body->>'network_snapshot_id' IS DISTINCT FROM g.coverage_snapshot
 OR p_body->>'source_kind' IS DISTINCT FROM 'OPERATIONAL_ROAD_NETWORK'
 OR p_body->>'path_policy' IS DISTINCT FROM 'DIRECTED_SHORTEST_DISTANCE_WITH_TIME_ON_SAME_PATH'
 OR p_body->>'edge_speed_profile' IS DISTINCT FROM g.speed_profile
 OR p_body->>'unavailable_policy' IS DISTINCT FROM 'FAIL_SCENARIO'
 OR (SELECT count(DISTINCT v) FROM jsonb_array_elements_text(p_body->'node_order') v)<>n
 THEN RAISE EXCEPTION 'INVALID_MATRIX_MANIFEST'; END IF;
 FOR node IN SELECT jsonb_array_elements_text(p_body->'node_order') LOOP
  IF NOT EXISTS(SELECT 1 FROM public.road_network_nodes WHERE osm_node_id=fleet_private.road_node_key(node) AND network_snapshot_id=g.coverage_snapshot AND active_flag) THEN RAISE EXCEPTION 'INVALID_MATRIX_NODE'; END IF;
 END LOOP;
 IF jsonb_array_length(p_body->'distance_km') IS DISTINCT FROM n OR jsonb_array_length(p_body->'travel_minutes') IS DISTINCT FROM n OR jsonb_array_length(p_body->'arc_status') IS DISTINCT FROM n THEN RAISE EXCEPTION 'INVALID_MATRIX_SHAPE'; END IF;
 FOR i IN 0..n-1 LOOP
 IF jsonb_array_length(p_body->'distance_km'->i) IS DISTINCT FROM n OR jsonb_array_length(p_body->'travel_minutes'->i) IS DISTINCT FROM n OR jsonb_array_length(p_body->'arc_status'->i) IS DISTINCT FROM n THEN RAISE EXCEPTION 'INVALID_MATRIX_SHAPE'; END IF;
 FOR j IN 0..n-1 LOOP
  status:=p_body->'arc_status'->i->>j;
  d:=(p_body->'distance_km'->i->>j)::numeric; t:=(p_body->'travel_minutes'->i->>j)::numeric;
  IF status IS DISTINCT FROM 'AVAILABLE' OR d IS NULL OR t IS NULL OR NOT(d>=0 AND d<'Infinity'::numeric AND t>=0 AND t<'Infinity'::numeric)
 OR d<>round(d,6) OR t<>round(t,6) OR (i=j AND (d<>0 OR t<>0)) OR (i<>j AND (d=0 OR t=0)) THEN RAISE EXCEPTION 'ROUTE_UNAVAILABLE_OR_INVALID_COST'; END IF;
 END LOOP; END LOOP;
 INSERT INTO routing_private.matrices(request_id,graph_id,body,digest) VALUES(p_request,p_graph,p_body,routing_private.hash(p_body)) RETURNING matrix_id INTO id;
 RETURN id;
END $$;


--
-- Name: submit_claim_reconciliation(uuid, boolean, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.submit_claim_reconciliation(p_claim uuid, p_handover_confirmed boolean, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE e public.claim_reconciliation_evidence%rowtype; rc public.claim_reconciliation_cases%rowtype;
BEGIN
 IF NOT routing_private.reconciliation_participant(p_claim) THEN RAISE EXCEPTION 'RECONCILIATION_PARTICIPANT_ONLY'; END IF;
 SELECT * INTO e FROM public.claim_reconciliation_evidence WHERE request_id=p_request;
 IF FOUND THEN
  IF e.actor_user_id IS DISTINCT FROM auth.uid() OR e.handover_confirmed IS DISTINCT FROM p_handover_confirmed OR NOT EXISTS(SELECT 1 FROM public.claim_reconciliation_cases WHERE case_id=e.case_id AND claim_id=p_claim) THEN RAISE EXCEPTION 'REQUEST_PAYLOAD_CONFLICT'; END IF;
  RETURN e.response;
 END IF;
 SELECT * INTO STRICT rc FROM public.claim_reconciliation_cases WHERE claim_id=p_claim;
 IF rc.evidence_round<>1 THEN RAISE EXCEPTION 'ROUND_AWARE_CLIENT_REQUIRED'; END IF;
 RETURN public.submit_claim_reconciliation_v2(p_claim,p_handover_confirmed,1,rc.evidence_version,p_request);
END $$;


--
-- Name: FUNCTION submit_claim_reconciliation(p_claim uuid, p_handover_confirmed boolean, p_request uuid); Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON FUNCTION public.submit_claim_reconciliation(p_claim uuid, p_handover_confirmed boolean, p_request uuid) IS 'Individual claim custody statements. Insufficient or conflicting evidence remains held; never auto-releases a dispatched claim.';


--
-- Name: submit_claim_reconciliation_v2(uuid, boolean, integer, bigint, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.submit_claim_reconciliation_v2(p_claim uuid, p_handover_confirmed boolean, p_expected_round integer, p_expected_version bigint, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE rc public.claim_reconciliation_cases%rowtype; prior jsonb; result jsonb; payload jsonb:=jsonb_build_object('claim',p_claim,'handover',p_handover_confirmed,'round',p_expected_round,'version',p_expected_version); actor text:='user:'||auth.uid();
BEGIN
 IF NOT routing_private.reconciliation_participant(p_claim) THEN RAISE EXCEPTION 'RECONCILIATION_PARTICIPANT_ONLY'; END IF;
 prior:=resolution_private.receipt(actor,p_request,'CLAIM_SUBMIT_V2',payload); IF prior IS NOT NULL THEN RETURN prior; END IF;
 PERFORM routing_private.lock_reconciliation_scope(p_claim);
 SELECT * INTO STRICT rc FROM public.claim_reconciliation_cases WHERE claim_id=p_claim FOR UPDATE;
 IF rc.evidence_round IS DISTINCT FROM p_expected_round OR rc.evidence_version IS DISTINCT FROM p_expected_version THEN RAISE EXCEPTION 'CASE_VERSION_STALE'; END IF;
 IF rc.resolved_at IS NOT NULL OR rc.review_requested_by IS NOT NULL OR p_handover_confirmed IS NULL THEN RAISE EXCEPTION 'CASE_NOT_ACCEPTING_EVIDENCE'; END IF;
 IF rc.evidence_round>1 AND rc.review_context IS DISTINCT FROM routing_private.coord_context(p_claim) THEN RAISE EXCEPTION 'REVIEW_CONTEXT_CHANGED'; END IF;
 INSERT INTO public.claim_reconciliation_evidence(request_id,case_id,actor_user_id,handover_confirmed,evidence_round) VALUES(p_request,rc.case_id,auth.uid(),p_handover_confirmed,rc.evidence_round);
 result:=routing_private.coord_decide(p_claim,p_request);
 UPDATE public.claim_reconciliation_evidence SET response=result WHERE request_id=p_request;
 UPDATE public.claim_reconciliation_cases SET evidence_version=evidence_version+1 WHERE case_id=rc.case_id;
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,claim_id,request_id,outcome,details)
 VALUES(auth.uid(),(SELECT role FROM public.user_profiles WHERE user_id=auth.uid()),'CLAIM',p_claim,'CLAIM_RECONCILIATION_EVIDENCE',p_claim,p_request,'SUCCESS',jsonb_build_object('handover_confirmed',p_handover_confirmed,'evidence_round',rc.evidence_round));
 RETURN resolution_private.save_receipt(actor,p_request,'CLAIM_SUBMIT_V2',payload,result);
END $$;


--
-- Name: submit_route_resolution_evidence(uuid, uuid, text, bigint, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.submit_route_resolution_evidence(p_case uuid, p_task uuid, p_assertion text, p_version bigint, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE actor text:=resolution_private.actor_key();payload jsonb:=jsonb_build_object('case',p_case,'task',p_task,'assertion',p_assertion,'version',p_version);prior jsonb;c resolution_private.cases%rowtype;i resolution_private.items%rowtype; old_assertion text; lock_claim uuid;
BEGIN
 PERFORM resolution_private.require_enabled();
 IF NOT resolution_private.allowed(p_case,auth.uid()) THEN RAISE EXCEPTION 'RESOLUTION_PARTICIPANT_ONLY'; END IF;
 prior:=resolution_private.receipt(actor,p_request,'EVIDENCE',payload);IF prior IS NOT NULL THEN RETURN prior;END IF;
 SELECT * INTO STRICT c FROM resolution_private.cases WHERE case_id=p_case;
 -- Choose an authorized participant anchor; the unchanged helper still locks
 -- the complete managed route in its existing source/vehicle/route order.
 IF p_task IS NULL THEN
  IF auth.uid()<>c.ngo_id OR p_assertion<>'VEHICLE_RETURNED_TO_NGO_CONTROL' THEN RAISE EXCEPTION 'NGO_VEHICLE_CONFIRMATION_REQUIRED'; END IF;
  SELECT claim_id INTO STRICT lock_claim FROM resolution_private.items WHERE case_id=p_case ORDER BY task_id LIMIT 1;
 ELSE
  SELECT * INTO STRICT i FROM resolution_private.items WHERE case_id=p_case AND task_id=p_task;
  IF auth.uid() NOT IN(c.ngo_id,i.source_actor) OR NOT EXISTS(SELECT 1 FROM public.user_profiles WHERE user_id=auth.uid() AND role=CASE WHEN auth.uid()=c.ngo_id THEN 'NGO' ELSE i.source_role END) THEN RAISE EXCEPTION 'ITEM_PARTICIPANT_ONLY'; END IF;
  lock_claim:=i.claim_id;
 END IF;
 PERFORM routing_private.lock_reconciliation_scope(lock_claim);
 SELECT * INTO STRICT c FROM resolution_private.cases WHERE case_id=p_case FOR UPDATE;
 IF c.resolved_at IS NOT NULL THEN RAISE EXCEPTION 'TERMINAL_RESOLUTION_IMMUTABLE'; END IF;
 IF p_version IS DISTINCT FROM c.version THEN RAISE EXCEPTION 'CASE_VERSION_STALE'; END IF;
 IF p_task IS NULL THEN
  IF auth.uid()<>c.ngo_id OR p_assertion<>'VEHICLE_RETURNED_TO_NGO_CONTROL' THEN RAISE EXCEPTION 'NGO_VEHICLE_CONFIRMATION_REQUIRED'; END IF;
 ELSE
  SELECT * INTO STRICT i FROM resolution_private.items WHERE case_id=p_case AND task_id=p_task;
  IF auth.uid() NOT IN(c.ngo_id,i.source_actor) OR NOT EXISTS(SELECT 1 FROM public.user_profiles WHERE user_id=auth.uid() AND role=CASE WHEN auth.uid()=c.ngo_id THEN 'NGO' ELSE i.source_role END) THEN RAISE EXCEPTION 'ITEM_PARTICIPANT_ONLY'; END IF;
  IF p_assertion IS NULL OR p_assertion NOT IN('NO_HANDOVER_SOURCE_RETAINS_GOODS','HANDOVER_TO_NGO_CONFIRMED','UNKNOWN_CUSTODY') THEN RAISE EXCEPTION 'CUSTODY_ASSERTION_REQUIRED'; END IF;
  IF p_assertion='HANDOVER_TO_NGO_CONFIRMED' AND i.initial_class='NEVER_STARTED' THEN RAISE EXCEPTION 'NEVER_STARTED_HANDOVER_FORBIDDEN'; END IF;
 END IF;
 old_assertion:=resolution_private.latest(p_case,p_task,auth.uid());
 UPDATE resolution_private.cases SET version=version+1,status=CASE WHEN p_assertion='UNKNOWN_CUSTODY' OR (old_assertion IS NOT NULL AND old_assertion<>p_assertion)
 OR (p_task IS NOT NULL AND resolution_private.latest(p_case,p_task,CASE WHEN auth.uid()=c.ngo_id THEN i.source_actor ELSE c.ngo_id END) IS NOT NULL
 AND resolution_private.latest(p_case,p_task,CASE WHEN auth.uid()=c.ngo_id THEN i.source_actor ELSE c.ngo_id END)<>p_assertion)
 THEN 'MANUAL_REVIEW' ELSE 'AWAITING_EVIDENCE' END WHERE case_id=p_case RETURNING * INTO c;
 INSERT INTO resolution_private.evidence(case_id,task_id,actor_id,assertion,version) VALUES(p_case,p_task,auth.uid(),p_assertion,c.version);
 IF p_task IS NOT NULL AND p_assertion='HANDOVER_TO_NGO_CONFIRMED' THEN
  PERFORM public.submit_claim_reconciliation(i.claim_id,true,p_request);
 END IF;
 PERFORM resolution_private.audit(c.route_id,p_case,CASE WHEN old_assertion IS NOT NULL THEN 'ROUTE_RESOLUTION_EVIDENCE_SUPERSEDED' ELSE 'ROUTE_RESOLUTION_EVIDENCE_SUBMITTED' END,p_request,jsonb_build_object('task_id',p_task,'assertion',p_assertion,'version',c.version));
 RETURN resolution_private.save_receipt(actor,p_request,'EVIDENCE',payload,jsonb_build_object('case_id',p_case,'version',c.version,'status',c.status));
END $$;


--
-- Name: submit_routing_candidate(uuid, uuid, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.submit_routing_candidate(p_request uuid, p_snapshot uuid, p_body jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE c routing_private.candidates%rowtype; BEGIN
 PERFORM routing_private.worker('geolock_planner');
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-candidate:'||p_request::text,0));
 SELECT * INTO c FROM routing_private.candidates WHERE request_id=p_request;
 IF FOUND THEN IF c.snapshot_id IS DISTINCT FROM p_snapshot OR c.body IS DISTINCT FROM p_body THEN RAISE EXCEPTION 'REQUEST_CONFLICT'; END IF; RETURN to_jsonb(c); END IF;
 IF p_request IS NULL OR NOT EXISTS(SELECT 1 FROM routing_private.snapshots WHERE snapshot_id=p_snapshot AND sealed_at IS NOT NULL) THEN RAISE EXCEPTION 'SEALED_SNAPSHOT_REQUIRED'; END IF;
 INSERT INTO routing_private.candidates(request_id,snapshot_id,body,digest) VALUES(p_request,p_snapshot,p_body,routing_private.hash(p_body)) RETURNING * INTO c;
 RETURN to_jsonb(c);
END $$;


--
-- Name: update_my_hub(uuid, text, text, double precision, double precision, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_my_hub(p_hub uuid, p_name text, p_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare v_actor uuid:=auth.uid(); v_h public.community_hubs%rowtype;
  v_snapshot text; v_node text; v_distance double precision; v_resolved_snapshot text;
  v_commitment_change boolean;
  v_road_location_change boolean;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  if nullif(btrim(p_name),'') is null or nullif(btrim(p_address),'') is null then
    raise exception 'HUB_NAME_AND_ADDRESS_REQUIRED';
  end if;
  if p_capacity_kg not between 50 and 250 then raise exception 'CAPACITY_MUST_BE_50_TO_250_KG'; end if;
  if p_lat is null or p_lon is null or p_lat not between -90 and 90 or p_lon not between -180 and 180 then
    raise exception 'INVALID_HUB_COORDINATES';
  end if;

  -- Lock coverage before the hub row to align with snapshot activation and
  -- registration. This does not lock or serialize registrations with each other.
  select c.network_snapshot_id into v_snapshot from public.road_network_coverage c
   where c.active_flag and c.dataset_kind='OPERATIONAL' and c.approved_at is not null
     and c.max_snap_distance_m=500 for share;
  select * into v_h from public.community_hubs h
   where h.hub_id=p_hub and h.admin_user_id=v_actor for update;
  if not found then raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN'; end if;
  v_road_location_change := not v_h.active_flag or v_h.road_node_id is null
    or v_h.address_text is distinct from btrim(p_address)
    or v_h.latitude is distinct from p_lat or v_h.longitude is distinct from p_lon;
  v_commitment_change := v_road_location_change
    or v_h.capacity_kg is distinct from p_capacity_kg;

  if v_commitment_change and (
    exists(select 1 from public.hub_inventory i where i.hub_id=p_hub
      and i.inventory_status in ('STORED','BATCHED','RECONCILIATION_REQUIRED'))
    or exists(select 1 from public.hub_reservations r where r.hub_id=p_hub
      and r.reservation_status='ACTIVE')
    or exists(select 1 from public.hub_batch_members m where m.hub_id=p_hub
      and m.membership_status='ACTIVE')
    or exists(select 1 from public.hub_batches b where b.hub_id=p_hub
      and b.batch_status in ('DRAFT','PUBLISHED','CLAIMED'))
  ) then raise exception 'HUB_HAS_ACTIVE_INVENTORY_OR_COMMITMENTS'; end if;

  if v_road_location_change then
    if v_snapshot is null then raise exception 'OPERATIONAL_ROAD_COVERAGE_UNAVAILABLE'; end if;
    select r.node_id,r.snap_distance_m,r.snapshot_id into v_node,v_distance,v_resolved_snapshot
      from public.geolock_resolve_road_node(p_lat,p_lon) r;
    if v_node is null or v_distance is null or v_distance<0 or v_distance>500
       or v_resolved_snapshot is distinct from v_snapshot then
      raise exception 'HUB_LOCATION_NOT_ROUTABLE';
    end if;
    update public.community_hubs set hub_name=btrim(p_name),address_text=btrim(p_address),
      latitude=p_lat,longitude=p_lon,capacity_kg=p_capacity_kg,road_node_id=v_node,
      active_flag=true where hub_id=p_hub and admin_user_id=v_actor;
  elsif v_h.capacity_kg is distinct from p_capacity_kg then
    v_node:=v_h.road_node_id;
    update public.community_hubs set hub_name=btrim(p_name),capacity_kg=p_capacity_kg
      where hub_id=p_hub and admin_user_id=v_actor;
  else
    v_node:=v_h.road_node_id;
    update public.community_hubs set hub_name=btrim(p_name)
      where hub_id=p_hub and admin_user_id=v_actor;
  end if;
  if v_road_location_change and not exists(select 1 from public.community_hubs h
      where h.hub_id=p_hub and h.road_node_id=v_node and h.active_flag) then
    raise exception 'HUB_LOCATION_NODE_MISMATCH';
  end if;
  insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,
    event_type,request_id,requested_state,resulting_state,reason_code,outcome)
  values(v_actor,'HUB_ADMIN','HUB',p_hub,'UPDATE_HUB_PROFILE',gen_random_uuid(),
    'UPDATED','UPDATED',case when v_commitment_change then 'LOCATION_AND_CAPACITY_VALIDATED' else 'PROFILE_FIELDS_UPDATED' end,
    'SUCCESS');
  return jsonb_build_object('hub_id',p_hub,'updated',true,'road_node_id',v_node);
end;
$$;


--
-- Name: update_my_profile(text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_my_profile(p_full_name text, p_phone text, p_ngo_name text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_user uuid := auth.uid();
  v_role text;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF nullif(btrim(p_full_name),'') IS NULL THEN RAISE EXCEPTION 'FULL_NAME_REQUIRED'; END IF;
  SELECT role INTO v_role FROM public.user_profiles WHERE user_id=v_user FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'PROFILE_NOT_FOUND'; END IF;

  UPDATE public.user_profiles
  SET full_name=btrim(p_full_name),phone_number=nullif(btrim(p_phone),'')
  WHERE user_id=v_user;

  IF v_role='NGO' THEN
    IF nullif(btrim(p_ngo_name),'') IS NULL THEN RAISE EXCEPTION 'NGO_NAME_REQUIRED'; END IF;
    UPDATE public.ngo_profiles SET ngo_name=btrim(p_ngo_name) WHERE user_id=v_user;
  END IF;

  INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,
    event_type,request_id,requested_state,resulting_state,outcome)
  VALUES(v_user,v_role,'USER',v_user,'UPDATE_PROFILE',gen_random_uuid(),v_role,v_role,'SUCCESS');
  RETURN jsonb_build_object('user_id',v_user,'role',v_role,'updated',true);
END;
$$;


--
-- Name: update_my_vehicle(uuid, bigint, text, text, numeric, numeric, numeric, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_my_vehicle(p_vehicle_id uuid, p_expected_version bigint, p_label text, p_vehicle_type text, p_capacity_kg numeric, p_fixed_cost_rm numeric, p_distance_cost_rm_per_km numeric, p_max_route_duration_min numeric) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE v_actor uuid:=fleet_private.require_ngo(); v public.vehicles%rowtype;
BEGIN
  SELECT * INTO v FROM public.vehicles WHERE vehicle_id=p_vehicle_id AND ngo_user_id=v_actor FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'VEHICLE_NOT_FOUND'; END IF;
  IF NOT v.active_flag THEN RAISE EXCEPTION 'VEHICLE_DEACTIVATED'; END IF;
  IF p_expected_version IS NULL OR v.vehicle_version<>p_expected_version THEN RAISE EXCEPTION 'VEHICLE_VERSION_CONFLICT'; END IF;
  PERFORM fleet_private.check_values(p_label,p_vehicle_type,p_capacity_kg,p_fixed_cost_rm,p_distance_cost_rm_per_km,p_max_route_duration_min);
  UPDATE public.vehicles SET vehicle_label=btrim(p_label),vehicle_type=btrim(p_vehicle_type),payload_capacity_kg=p_capacity_kg,
    fixed_cost_rm=p_fixed_cost_rm,distance_cost_rm_per_km=p_distance_cost_rm_per_km,max_route_duration_min=p_max_route_duration_min
    WHERE vehicle_id=v.vehicle_id RETURNING * INTO v;
  RETURN to_jsonb(v)-'registration_payload';
END $$;


--
-- Name: verify_my_hub_admin(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.verify_my_hub_admin(p_contact_phone text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $_$
declare v_actor uuid := auth.uid(); v_phone text := public.geolock_normalise_phone(p_contact_phone);
  v_h public.community_hubs%rowtype;
begin
  if v_actor is null then raise exception 'UNAUTHENTICATED'; end if;
  if v_phone is null or v_phone !~ '^\+?[0-9]{9,15}$' then
    raise exception 'INVALID_CONTACT_PHONE';
  end if;
  perform pg_advisory_xact_lock(hashtext('geolock.hub_registration'));
  select * into v_h from public.community_hubs h where h.admin_user_id = v_actor
  order by h.created_at limit 1;
  if not found then raise exception 'HUB_NOT_FOUND_OR_FORBIDDEN'; end if;
  if exists (select 1 from public.user_profiles u
             join public.hub_admin_profiles p on p.user_id = u.user_id
             where public.geolock_normalise_phone(u.phone_number) = v_phone
               and u.user_id <> v_actor) then
    raise exception 'CONTACT_PHONE_IN_USE';
  end if;
  perform public.geolock_assert_hub_spacing(v_h.hub_id, v_h.latitude, v_h.longitude);
  update public.user_profiles set phone_number = v_phone where user_id = v_actor;
  update public.hub_admin_profiles
     set hub_address = v_h.address_text, latitude = v_h.latitude, longitude = v_h.longitude,
         verified_at = coalesce(verified_at, clock_timestamp())
   where user_id = v_actor;
  return jsonb_build_object('hub_id', v_h.hub_id, 'verified', true);
end $_$;


--
-- Name: verify_ngo_location(uuid, boolean, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.verify_ngo_location(p_ngo uuid, p_verified boolean, p_reason text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'pg_temp'
    AS $$
declare
  v_ngo public.ngo_profiles%rowtype;
  v_node text;
  v_dist double precision;
  v_prev text;
  v_new text;
  v_eligible integer;
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and session_user not in ('postgres', 'supabase_admin') then
    raise exception 'TRUSTED_VERIFIER_ONLY';
  end if;
  if p_ngo is null or p_verified is null then raise exception 'NGO_AND_DECISION_REQUIRED'; end if;
  if nullif(btrim(p_reason), '') is null then raise exception 'VERIFICATION_REASON_REQUIRED'; end if;

  select * into v_ngo from public.ngo_profiles where user_id = p_ngo for update;
  if not found then raise exception 'NGO_NOT_FOUND'; end if;
  v_prev := case when v_ngo.location_verified_at is null then 'UNVERIFIED' else 'VERIFIED' end;

  if p_verified then
    select node_id, snap_distance_m into v_node, v_dist
      from public.geolock_resolve_road_node(v_ngo.latitude, v_ngo.longitude);
    if v_node is null then raise exception 'NGO_LOCATION_NOT_ROUTABLE'; end if;
  end if;
  v_new := case when p_verified then 'VERIFIED' else 'UNVERIFIED' end;

  update public.ngo_profiles
     set location_verified_at = case when p_verified then clock_timestamp() end,
         road_node_id = v_node
   where user_id = p_ngo;
  update public.vehicles set depot_road_node_id = null where ngo_user_id = p_ngo;

  perform public.geolock_refresh_ngo_road_eligibility(p_ngo);
  select count(*) into v_eligible from public.ngo_listing_road_eligibility
   where ngo_user_id = p_ngo and outcome = 'ELIGIBLE';

  insert into public.audit_events(actor_user_id, actor_role, entity_type, entity_id,
    event_type, request_id, previous_state, requested_state, resulting_state,
    reason_code, outcome, details)
  values (null, 'SYSTEM', 'NGO', p_ngo, 'VERIFY_NGO_LOCATION', gen_random_uuid(),
    v_prev, v_new, v_new, p_reason, 'SUCCESS',
    jsonb_build_object('road_node_id', v_node,
                       'snap_distance_m', round(v_dist::numeric, 1),
                       'eligible_open_listings', v_eligible));

  return jsonb_build_object('ngo_user_id', p_ngo, 'location_status', v_new,
    'road_node_id', v_node, 'snap_distance_m', round(v_dist::numeric, 1),
    'eligible_open_listings', v_eligible);
end $$;


--
-- Name: actor_key(); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.actor_key() RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$ BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.user_profiles WHERE user_id=auth.uid()) THEN RAISE EXCEPTION 'AUTHENTICATION_REQUIRED'; END IF;
 RETURN 'user:'||auth.uid()::text;
END $$;


--
-- Name: allowed(uuid, uuid); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.allowed(p_case uuid, p_actor uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT p_actor IS NOT NULL AND EXISTS(SELECT 1 FROM resolution_private.cases c JOIN public.user_profiles u ON u.user_id=p_actor WHERE c.case_id=p_case AND ((c.ngo_id=p_actor AND u.role='NGO') OR EXISTS(SELECT 1 FROM resolution_private.items i WHERE i.case_id=c.case_id AND i.source_actor=p_actor AND i.source_role=u.role)))
$$;


--
-- Name: assert_test_scope(uuid); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.assert_test_scope(p_route uuid) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE ids uuid[];b routing_private.bindings%rowtype;BEGIN
 SELECT * INTO b FROM routing_private.bindings WHERE route_id=p_route;
 SELECT array_agg(t.claim_id ORDER BY t.claim_id) INTO ids FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) WHERE i.route_id=p_route;
 IF EXISTS(SELECT 1 FROM resolution_private.test_runs WHERE fixture_claim_ids && ids) AND NOT EXISTS(SELECT 1 FROM resolution_private.test_runs WHERE ngo_id=b.ngo_id AND vehicle_id=b.vehicle_id AND ids <@ fixture_claim_ids) THEN RAISE EXCEPTION 'MIXED_SYNTHETIC_ROUTE_FORBIDDEN'; END IF;
END $$;


--
-- Name: audit(uuid, uuid, text, uuid, jsonb); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.audit(p_route uuid, p_case uuid, p_event text, p_request uuid, p_details jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE actor uuid;role_name text;principal text;label text;BEGIN
 IF EXISTS(SELECT 1 FROM resolution_private.operators WHERE login_name=session_user) THEN
  PERFORM resolution_private.operator_key();
  principal:=session_user::text;
  SELECT operator_label INTO STRICT label FROM resolution_private.operators WHERE login_name=session_user AND active;
  actor:=NULL;role_name:='SYSTEM';
 ELSE
  actor:=auth.uid();role_name:=CASE WHEN actor IS NULL THEN 'SYSTEM' ELSE (SELECT role FROM public.user_profiles WHERE user_id=actor) END;
 END IF;
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,request_id,outcome,details)
 VALUES(actor,role_name,'ROUTE',p_route,p_event,p_request,'SUCCESS',p_details||jsonb_build_object('case_id',p_case,'operator_principal',principal,'operator_label',label,'transaction_id',pg_current_xact_id()::text));
END $$;


--
-- Name: audit_provenance(); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.audit_provenance() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE r resolution_private.test_runs%rowtype; rid uuid; BEGIN
 -- Also cover existing donation-transition audit helpers used by finalization.
 IF EXISTS(SELECT 1 FROM resolution_private.operators WHERE login_name=session_user) THEN
  PERFORM resolution_private.operator_key();
  NEW.actor_user_id:=NULL;NEW.actor_role:='SYSTEM';
  NEW.details:=coalesce(NEW.details,'{}')||jsonb_build_object('operator_principal',session_user::text,
   'operator_label',(SELECT operator_label FROM resolution_private.operators WHERE login_name=session_user AND active));
 END IF;
 IF NEW.details ? 'simulation' OR NEW.details ? 'test_run_id' OR NEW.details ? 'test_manifest_digest' THEN RAISE EXCEPTION 'CLIENT_TEST_PROVENANCE_FORBIDDEN'; END IF;
 rid:=CASE WHEN NEW.entity_type='ROUTE' THEN NEW.entity_id ELSE NULL END;
 SELECT tr.* INTO r FROM resolution_private.test_runs tr WHERE
 (NEW.claim_id=ANY(tr.fixture_claim_ids)) OR (rid IS NOT NULL AND EXISTS(
 SELECT 1 FROM routing_private.bindings b WHERE b.route_id=rid AND b.ngo_id=tr.ngo_id AND b.vehicle_id=tr.vehicle_id
 AND NOT EXISTS(SELECT 1 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) WHERE i.route_id=rid AND NOT(t.claim_id=ANY(tr.fixture_claim_ids))))) LIMIT 1;
 IF FOUND THEN NEW.details:=coalesce(NEW.details,'{}')||jsonb_build_object('simulation',true,'test_run_id',r.run_id,'test_manifest_digest',r.manifest_digest); END IF;
 RETURN NEW;
END $$;


--
-- Name: immutable(); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.immutable() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$ BEGIN RAISE EXCEPTION 'RESOLUTION_HISTORY_IMMUTABLE'; END $$;


--
-- Name: latest(uuid, uuid, uuid); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.latest(p_case uuid, p_task uuid, p_actor uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT assertion FROM resolution_private.evidence WHERE case_id=p_case AND task_id IS NOT DISTINCT FROM p_task AND actor_id=p_actor ORDER BY version DESC LIMIT 1
$$;


--
-- Name: cases; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.cases (
    case_id uuid DEFAULT gen_random_uuid() NOT NULL,
    route_id uuid NOT NULL,
    ngo_id uuid NOT NULL,
    version bigint DEFAULT 1 NOT NULL,
    status text NOT NULL,
    reason text NOT NULL,
    manifest_digest text NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    resolved_at timestamp with time zone,
    CONSTRAINT cases_status_check CHECK ((status = ANY (ARRAY['AWAITING_EVIDENCE'::text, 'MANUAL_REVIEW'::text, 'RESOLVED'::text])))
);


--
-- Name: lock_case(uuid); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.lock_case(p_case uuid) RETURNS resolution_private.cases
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE c resolution_private.cases%rowtype;b routing_private.bindings%rowtype;ids uuid[];BEGIN
 SELECT * INTO STRICT c FROM resolution_private.cases WHERE case_id=p_case;
 SELECT * INTO STRICT b FROM routing_private.bindings WHERE route_id=c.route_id;
 PERFORM 1 FROM public.ngo_profiles WHERE user_id=c.ngo_id FOR SHARE;
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-ngo:'||c.ngo_id::text,0));
 SELECT array_agg(task_id ORDER BY task_id) INTO ids FROM routing_private.items WHERE route_id=c.route_id;
 PERFORM routing_private.lock_sources(ids);
 PERFORM 1 FROM public.vehicles WHERE vehicle_id=b.vehicle_id FOR UPDATE;
 PERFORM 1 FROM public.pickup_routes WHERE route_id=c.route_id FOR UPDATE;
 PERFORM 1 FROM public.pickup_tasks WHERE task_id=ANY(ids) ORDER BY task_id FOR UPDATE;
 PERFORM 1 FROM routing_private.bindings WHERE route_id=c.route_id FOR UPDATE;
 SELECT * INTO STRICT c FROM resolution_private.cases WHERE case_id=p_case FOR UPDATE;
 RETURN c;
END $$;


--
-- Name: manifest(uuid); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.manifest(p_route uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT routing_private.hash(coalesce(jsonb_agg(jsonb_build_object('task_id',task_id,'ordinal',ordinal) ORDER BY ordinal),'[]')) FROM routing_private.items WHERE route_id=p_route
$$;


--
-- Name: operator_key(); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.operator_key() RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$ BEGIN
 -- Native operators never inherit an authenticated participant's JWT context.
 -- Inspect raw settings first: even malformed JSON/UUIDs must fail before replay.
 IF coalesce(current_setting('request.jwt.claim.sub',true),'')<>''
 OR coalesce(current_setting('request.jwt.claims',true),'')<>''
 OR coalesce(current_setting('request.jwt.claim.role',true),'')<>'' THEN RAISE EXCEPTION 'RESOLVER_JWT_CONTEXT_FORBIDDEN'; END IF;
 IF NOT pg_has_role(session_user,'geolock_route_resolver','MEMBER') OR NOT EXISTS(SELECT 1 FROM resolution_private.operators WHERE login_name=session_user AND active) THEN RAISE EXCEPTION 'RESTRICTED_RESOLVER_REQUIRED'; END IF;
 RETURN 'resolver:'||session_user;
END $$;


--
-- Name: receipt(text, uuid, text, jsonb); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.receipt(p_actor text, p_request uuid, p_operation text, p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE r resolution_private.requests%rowtype; BEGIN
 IF p_request IS NULL THEN RAISE EXCEPTION 'REQUEST_REQUIRED'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('route-resolution-request:'||p_actor||':'||p_request,0));
 SELECT * INTO r FROM resolution_private.requests WHERE actor_key=p_actor AND request_id=p_request;
 IF FOUND THEN
  IF r.operation<>p_operation OR r.payload_digest<>routing_private.hash(p_payload) THEN RAISE EXCEPTION 'REQUEST_PAYLOAD_CONFLICT'; END IF;
  RETURN r.result;
 END IF; RETURN NULL;
END $$;


--
-- Name: release_allowed(uuid, text); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.release_allowed(p_donation uuid, p_target text) RETURNS boolean
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT EXISTS(SELECT 1 FROM resolution_private.permits p JOIN resolution_private.cases c USING(case_id)
 JOIN resolution_private.items ri ON ri.case_id=p.case_id AND ri.task_id=p.task_id
 JOIN public.pickup_tasks t ON t.task_id=p.task_id JOIN public.listings l USING(listing_id)
 WHERE p.transaction_id=pg_current_xact_id() AND c.resolved_at IS NULL
 AND pg_has_role(session_user,'geolock_route_resolver','MEMBER')
 AND EXISTS(SELECT 1 FROM resolution_private.operators WHERE login_name=session_user AND active)
 AND resolution_private.latest(c.case_id,p.task_id,c.ngo_id)='NO_HANDOVER_SOURCE_RETAINS_GOODS'
 AND resolution_private.latest(c.case_id,p.task_id,ri.source_actor)='NO_HANDOVER_SOURCE_RETAINS_GOODS'
 AND ((l.source_type='DIRECT_DONATION' AND l.donation_id=p_donation AND p_target='AVAILABLE')
 OR (l.source_type='HUB_BATCH' AND p_target='BATCHED' AND EXISTS(SELECT 1 FROM public.hub_batch_members m WHERE m.batch_id=l.batch_id AND m.donation_id=p_donation AND m.membership_status='ACTIVE'))))
$$;


--
-- Name: require_enabled(); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.require_enabled() RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$ BEGIN
 IF NOT (SELECT enabled FROM resolution_private.config WHERE singleton) THEN RAISE EXCEPTION 'ROUTE_RESOLUTION_DISABLED'; END IF;
END $$;


--
-- Name: save_receipt(text, uuid, text, jsonb, jsonb); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.save_receipt(p_actor text, p_request uuid, p_operation text, p_payload jsonb, p_result jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$ BEGIN
 INSERT INTO resolution_private.requests VALUES(p_actor,p_request,p_operation,routing_private.hash(p_payload),p_result); RETURN p_result;
END $$;


--
-- Name: test_metadata(uuid); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.test_metadata(p_route uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT jsonb_build_object('simulation',true,'test_run_id',tr.run_id,'test_manifest_digest',tr.manifest_digest) FROM resolution_private.test_runs tr JOIN routing_private.bindings b ON b.ngo_id=tr.ngo_id AND b.vehicle_id=tr.vehicle_id
 WHERE b.route_id=p_route AND NOT EXISTS(SELECT 1 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id) WHERE i.route_id=p_route AND NOT(t.claim_id=ANY(tr.fixture_claim_ids))) LIMIT 1
$$;


--
-- Name: test_scope_guard(); Type: FUNCTION; Schema: resolution_private; Owner: -
--

CREATE FUNCTION resolution_private.test_scope_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE rid uuid;BEGIN
 IF NEW.task_status IS DISTINCT FROM OLD.task_status THEN
  SELECT route_id INTO rid FROM routing_private.items WHERE task_id=OLD.task_id AND released_at IS NULL;
  IF rid IS NOT NULL THEN PERFORM resolution_private.assert_test_scope(rid); END IF;
 END IF;RETURN NEW;
END $$;


--
-- Name: actor_lock(uuid, boolean); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.actor_lock(p_ngo uuid, p_active boolean DEFAULT true) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ BEGIN
 IF current_setting('transaction_isolation')<>'read committed' THEN RAISE EXCEPTION 'READ_COMMITTED_REQUIRED'; END IF;
 IF auth.uid() IS DISTINCT FROM p_ngo THEN RAISE EXCEPTION 'NOT_ROUTE_OWNER'; END IF;
 PERFORM 1 FROM public.ngo_profiles WHERE user_id=p_ngo AND (NOT p_active OR active_flag) FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'ACTIVE_NGO_REQUIRED'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-ngo:'||p_ngo::text,0));
END $$;


--
-- Name: admissible(jsonb, uuid, timestamp with time zone, jsonb); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.admissible(p jsonb, p_ngo uuid, p_cut timestamp with time zone, p_policy jsonb) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
 SELECT coalesce(
 p->'task'->>'ngo_user_id'=p_ngo::text AND p->'claim'->>'ngo_user_id'=p_ngo::text
 AND p->>'has_route_assignment'='false'
 AND p->'task'->>'task_status'='CONFIRMED' AND p->'claim'->>'claim_status'='ACTIVE'
 AND p->'lease'->>'lease_status'='ACTIVE' AND p->'listing'->>'listing_status'='CLAIMED'
 AND (p->'task'->>'created_at')::timestamptz<=p_cut AND (p->'lease'->>'issued_at')::timestamptz<=p_cut
 AND CASE WHEN routing_private.per_task_lease(p_policy) THEN
  -- Phase 2 (scenario contract v2): safe lower bound only. The earliest possible
  -- service completion plus the dispatch margin must be strictly before expiry.
  -- CP-SAT, the validator and authorisation enforce each stop's own deadline.
  (p->'lease'->>'expires_at')::timestamptz>(routing_private.task_window(p,p_cut,p_policy)->>'start')::timestamptz
   +make_interval(secs=>(((routing_private.task_window(p,p_cut,p_policy)->>'service')::numeric+(p_policy->>'dispatch_margin_minutes')::numeric)*60)::double precision)
 ELSE
 (p->'lease'->>'expires_at')::timestamptz>p_cut+make_interval(secs=>(((p_policy->>'horizon_minutes')::numeric+(p_policy->>'dispatch_margin_minutes')::numeric)*60)::double precision)
 AND ((p->'listing'->>'listing_expires_at') IS NULL OR (p->'listing'->>'listing_expires_at')::timestamptz>p_cut+make_interval(secs=>(((p_policy->>'horizon_minutes')::numeric+(p_policy->>'dispatch_margin_minutes')::numeric)*60)::double precision))
 END
 AND p->'task'->>'pickup_road_node_id'=p->'listing'->>'pickup_road_node_id'
 AND (p->'task'->>'load_kg')::numeric=(p->'listing'->>'listing_weight_kg')::numeric
 AND jsonb_array_length(p->'donations')>0
 AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(p->'donations') d WHERE d->>'donation_status' IS DISTINCT FROM 'CLAIMED')
 AND ((p->'listing'->>'source_type'='DIRECT_DONATION' AND jsonb_array_length(p->'donations')=1
  AND p->'donations'->0->>'collection_path'='DIRECT_PICKUP'
  AND p->'donations'->0->>'pickup_road_node_id'=p->'listing'->>'pickup_road_node_id')
 OR (p->'listing'->>'source_type'='HUB_BATCH' AND p->'batch'->>'batch_status'='PUBLISHED'
  AND (p->'batch'->>'batch_donation_count')::integer=jsonb_array_length(p->'donations')
  AND (p->'batch'->>'batch_weight_kg')::numeric=(p->'listing'->>'listing_weight_kg')::numeric
  AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(p->'donations') d WHERE d->>'collection_path' IS DISTINCT FROM 'HUB_COLLECTION')
  AND (p->'hub'->>'active_flag')::boolean AND p->'hub'->>'road_node_id'=p->'listing'->>'pickup_road_node_id'
  AND jsonb_array_length(p->'inventory')=jsonb_array_length(p->'donations')
  AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(p->'inventory') h WHERE h->>'inventory_status' IS DISTINCT FROM 'BATCHED'
    OR h->>'hub_id' IS DISTINCT FROM p->'batch'->>'hub_id')))
 AND (routing_private.task_window(p,p_cut,p_policy)->>'end')::timestamptz >=
     (routing_private.task_window(p,p_cut,p_policy)->>'start')::timestamptz + make_interval(secs=>((routing_private.task_window(p,p_cut,p_policy)->>'service')::numeric*60)::double precision)
 ,false)
$$;


--
-- Name: append_only(); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.append_only() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ BEGIN RAISE EXCEPTION 'ROUTING_ARTIFACT_IMMUTABLE'; END $$;


--
-- Name: arc(jsonb, text, text); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.arc(p_matrix jsonb, p_from text, p_to text) RETURNS jsonb
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE i integer; j integer; BEGIN
 SELECT ordinality::integer-1 INTO i FROM jsonb_array_elements_text(p_matrix->'node_order') WITH ORDINALITY WHERE value=p_from;
 SELECT ordinality::integer-1 INTO j FROM jsonb_array_elements_text(p_matrix->'node_order') WITH ORDINALITY WHERE value=p_to;
 IF i IS NULL OR j IS NULL OR p_matrix->'arc_status'->i->>j IS DISTINCT FROM 'AVAILABLE' THEN RAISE EXCEPTION 'ROUTE_UNAVAILABLE'; END IF;
 RETURN jsonb_build_object('km',p_matrix->'distance_km'->i->j,'minutes',p_matrix->'travel_minutes'->i->j);
END $$;


--
-- Name: can_cancel_released_unstarted(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.can_cancel_released_unstarted(p_route uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT routing_private.coord_can_cancel(p_route) AND NOT EXISTS(SELECT 1 FROM routing_private.items WHERE route_id=p_route AND released_at IS NULL)
$$;


--
-- Name: candidate_deadline(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.candidate_deadline(p_candidate uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE c routing_private.candidates%rowtype; s routing_private.snapshots%rowtype; m jsonb; pol jsonb; per_task boolean; margin interval;
 r jsonb; st jsonb; obs jsonb; win jsonb; node text; a interval; best timestamptz; why text; cand timestamptz; lease_min timestamptz;
 validity timestamptz; one_us interval:=make_interval(secs=>0.000001);
BEGIN
 SELECT * INTO STRICT c FROM routing_private.candidates WHERE candidate_id=p_candidate;
 SELECT * INTO STRICT s FROM routing_private.snapshots WHERE snapshot_id=c.snapshot_id;
 SELECT body INTO STRICT m FROM routing_private.matrices WHERE matrix_id=s.matrix_id;
 pol:=s.body->'policy'; per_task:=routing_private.per_task_lease(pol);
 margin:=make_interval(secs=>((pol->>'dispatch_margin_minutes')::numeric*60)::double precision);
 validity:=s.cutoff+make_interval(secs=>(coalesce((pol->>'candidate_validity_minutes')::numeric,60)*60)::double precision);
 best:=validity; why:='VALIDITY_WINDOW';
 FOR r IN SELECT value FROM jsonb_array_elements(c.body->'plan'->'routes') LOOP
  node:=r->>'start_node_id'; a:=interval '0'; lease_min:=NULL;
  FOR st IN SELECT value FROM jsonb_array_elements(r->'stops') LOOP
   obs:=routing_private.snapshot_task(s.body,(st->>'task_id')::uuid);
   win:=routing_private.task_window(obs,s.cutoff,pol);
   a:=a+make_interval(secs=>((routing_private.arc(m,node,st->>'road_node_id')->>'minutes')::numeric*60)::double precision)
       +make_interval(secs=>((win->>'service')::numeric*60)::double precision);
   cand:=(win->>'end')::timestamptz-a; IF cand<best THEN best:=cand; why:='SERVICE_WINDOW'; END IF;
   IF per_task THEN
    cand:=(obs->'lease'->>'expires_at')::timestamptz-margin-a-one_us; IF cand<best THEN best:=cand; why:='LEASE'; END IF;
   ELSE
    lease_min:=least(lease_min,(obs->'lease'->>'expires_at')::timestamptz);
   END IF;
   node:=st->>'road_node_id';
  END LOOP;
  a:=a+make_interval(secs=>((routing_private.arc(m,node,r->>'end_node_id')->>'minutes')::numeric*60)::double precision);
  cand:=s.cutoff+make_interval(secs=>((pol->>'horizon_minutes')::numeric*60)::double precision)-a; IF cand<best THEN best:=cand; why:='HORIZON'; END IF;
  IF NOT per_task AND lease_min IS NOT NULL THEN
   cand:=lease_min-margin-a-one_us; IF cand<best THEN best:=cand; why:='LEASE'; END IF;
  END IF;
 END LOOP;
 RETURN jsonb_build_object('candidate_id',p_candidate,'snapshot_cutoff',s.cutoff,'valid_until',validity,
  'effective_deadline',best,'deadline_reason',why,'lease_policy',CASE WHEN per_task THEN 'PER_TASK_SERVICE_COMPLETION' ELSE 'WHOLE_HORIZON' END);
END $$;


--
-- Name: check_remaining(uuid, uuid, timestamp with time zone); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.check_remaining(p_route uuid, p_next uuid, p_now timestamp with time zone) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE b routing_private.bindings%rowtype; s routing_private.snapshots%rowtype; m jsonb; pol jsonb; win jsonb; obs jsonb;
 v public.vehicles%rowtype; i record; proj jsonb; st jsonb; node text; at_time timestamptz; finish timestamptz; origin timestamptz; first_id uuid;
BEGIN
 SELECT * INTO STRICT b FROM routing_private.bindings WHERE route_id=p_route; IF routing_private.coord_checkpoint_required(p_route) THEN RAISE EXCEPTION 'VEHICLE_AT_DEPOT_CHECKPOINT_REQUIRED'; END IF;
 SELECT sn.* INTO STRICT s FROM routing_private.candidates c JOIN routing_private.snapshots sn USING(snapshot_id) WHERE c.candidate_id=b.candidate_id;
 SELECT body INTO STRICT m FROM routing_private.matrices WHERE matrix_id=s.matrix_id;
 IF NOT EXISTS(SELECT 1 FROM public.pickup_routes r WHERE r.route_id=p_route AND r.ngo_user_id=b.ngo_id AND r.vehicle_id=b.vehicle_id
 AND r.matrix_id=s.matrix_id::text AND r.validation_reference=b.candidate_id::text)
 OR (SELECT count(*) FROM public.pickup_route_stops WHERE route_id=p_route)<>(SELECT count(*) FROM routing_private.items WHERE route_id=p_route AND NOT routing_private.is_detached(p_route,task_id))
 OR EXISTS(SELECT 1 FROM routing_private.items x WHERE x.route_id=p_route AND NOT routing_private.is_detached(p_route,x.task_id) AND NOT EXISTS(SELECT 1 FROM public.pickup_route_stops z
 WHERE z.route_id=p_route AND z.task_id=x.task_id AND z.stop_order=x.ordinal AND z.ngo_user_id=b.ngo_id))
 THEN RAISE EXCEPTION 'ROUTE_BINDING_DRIFT'; END IF;
 pol:=s.body->'policy'; SELECT * INTO STRICT v FROM public.vehicles WHERE vehicle_id=b.vehicle_id;
 IF b.closed_at IS NOT NULL OR v.vehicle_version<>b.vehicle_version OR NOT v.active_flag OR NOT v.available_for_planning
 OR v.depot_road_node_id IS DISTINCT FROM fleet_private.require_depot(b.ngo_id)
 OR routing_private.ngo_observation(b.ngo_id) IS DISTINCT FROM s.body->'ngo'
 OR (SELECT route_status FROM public.pickup_routes WHERE route_id=p_route) NOT IN ('AUTHORISED','IN_PROGRESS')
 THEN RAISE EXCEPTION 'DISPATCH_AUTHORITY_STALE'; END IF;
 IF EXISTS(SELECT 1 FROM resolution_private.cases c WHERE c.route_id=p_route AND c.status IN ('AWAITING_EVIDENCE','MANUAL_REVIEW')) THEN RAISE EXCEPTION 'WHOLE_ROUTE_INTERRUPTION_REQUIRES_RECONCILIATION'; END IF;
 IF p_now<b.departure_at THEN RAISE EXCEPTION 'BEFORE_AUTHORIZED_DEPARTURE'; END IF;
 IF EXISTS(SELECT 1 FROM routing_private.items x JOIN public.pickup_tasks t USING(task_id) WHERE x.route_id=p_route AND t.task_status='DISPATCHED') THEN RAISE EXCEPTION 'PREVIOUS_PICKUP_UNRESOLVED'; END IF;
 SELECT task_id INTO first_id FROM routing_private.items x WHERE x.route_id=p_route AND x.released_at IS NULL AND x.collected_at IS NULL AND NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=x.route_id AND d.task_id=x.task_id AND d.status='DEFERRED') ORDER BY x.ordinal LIMIT 1;
 IF first_id IS DISTINCT FROM p_next THEN RAISE EXCEPTION 'STOP_ORDER_REQUIRED'; END IF;
 IF routing_private.per_task_lease(pol) THEN
  -- Phase 2: each remaining stop is judged against its own projected service
  -- completion. Any infeasible stop blocks dispatch (never skipped silently);
  -- the NGO resolves it with detach_my_unstarted_stop, then this re-runs.
  proj:=routing_private.project_remaining(p_route,p_now);
  FOR st IN SELECT value FROM jsonb_array_elements(proj->'stops') LOOP
   IF (st->>'stale')::boolean THEN RAISE EXCEPTION 'DISPATCH_SOURCE_STALE'; END IF;
   IF NOT (st->>'feasible')::boolean THEN RAISE EXCEPTION 'DISPATCH_WINDOW_OR_LEASE_EXPIRED'; END IF;
  END LOOP;
  IF NOT (proj->>'return_feasible')::boolean THEN RAISE EXCEPTION 'REMAINING_ROUTE_INFEASIBLE'; END IF;
  RETURN;
 END IF;
 node:=v.depot_road_node_id;
 SELECT t.pickup_road_node_id INTO node FROM routing_private.items x JOIN public.pickup_tasks t USING(task_id)
 WHERE x.route_id=p_route AND x.collected_at IS NOT NULL ORDER BY ordinal DESC LIMIT 1;
 node:=coalesce(node,v.depot_road_node_id); IF routing_private.coord_checkpoint(p_route)>coalesce((SELECT max(collected_at) FROM routing_private.items WHERE route_id=p_route),'-infinity') THEN node:=v.depot_road_node_id; END IF; at_time:=p_now; origin:=coalesce(b.started_at,p_now);
 FOR i IN SELECT x.* FROM routing_private.items x WHERE x.route_id=p_route AND x.released_at IS NULL AND x.collected_at IS NULL AND NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=x.route_id AND d.task_id=x.task_id AND d.status='DEFERRED') ORDER BY x.ordinal LOOP
  obs:=routing_private.observe_task(i.task_id);
  IF routing_private.task_digest(obs) IS DISTINCT FROM i.observation_digest
  OR NOT EXISTS(SELECT 1 FROM public.active_task_route_assignments WHERE task_id=i.task_id AND route_id=p_route)
  THEN RAISE EXCEPTION 'DISPATCH_SOURCE_STALE'; END IF;
  win:=routing_private.task_window(obs,s.cutoff,pol);
  at_time:=at_time+make_interval(secs=>((routing_private.arc(m,node,obs->'task'->>'pickup_road_node_id')->>'minutes')::numeric*60)::double precision);
  at_time:=greatest(at_time,(win->>'start')::timestamptz)+make_interval(secs=>((win->>'service')::numeric*60)::double precision);
  IF at_time>(win->>'end')::timestamptz OR (obs->'lease'->>'expires_at')::timestamptz<=at_time THEN RAISE EXCEPTION 'DISPATCH_WINDOW_OR_LEASE_EXPIRED'; END IF;
  node:=obs->'task'->>'pickup_road_node_id';
 END LOOP;
 finish:=at_time+make_interval(secs=>((routing_private.arc(m,node,v.depot_road_node_id)->>'minutes')::numeric*60)::double precision);
 IF finish>origin+make_interval(secs=>(v.max_route_duration_min*60)::double precision)
 OR finish>s.cutoff+make_interval(secs=>((pol->>'horizon_minutes')::numeric*60)::double precision)
 OR EXISTS(SELECT 1 FROM routing_private.items x JOIN public.pickup_tasks t USING(task_id) JOIN public.claim_leases le USING(claim_id)
 WHERE x.route_id=p_route AND x.released_at IS NULL AND x.collected_at IS NULL AND NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=x.route_id AND d.task_id=x.task_id AND d.status='DEFERRED') AND le.expires_at<=finish+make_interval(secs=>((pol->>'dispatch_margin_minutes')::numeric*60)::double precision))
 THEN RAISE EXCEPTION 'REMAINING_ROUTE_INFEASIBLE'; END IF;
END $$;


--
-- Name: claim_eligibility_costs(bigint[], bigint[], bigint, text, integer); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.claim_eligibility_costs(p_sources bigint[], p_targets bigint[], p_anchor bigint, p_snapshot text, p_radius integer) RETURNS TABLE(source_node bigint, target_node bigint, road_km double precision, outcome text)
    LANGUAGE sql
    SET search_path TO 'pg_catalog', 'extensions', 'pg_temp'
    AS $$
  WITH anchor AS MATERIALIZED (
    SELECT n.geog, n.latitude, n.longitude,
           routing_private.claim_eligibility_search_radius(p_snapshot, p_radius) AS search_m
    FROM public.road_network_nodes n
    WHERE n.osm_node_id = p_anchor AND n.active_flag AND n.network_snapshot_id = p_snapshot
      AND p_snapshot = public.geolock_active_road_snapshot()
      AND (p_sources = ARRAY[p_anchor] OR p_targets = ARRAY[p_anchor])
  ), sources AS MATERIALIZED (
    SELECT DISTINCT n.osm_node_id, n.component_id, extensions.ST_DWithin(n.geog, a.geog, a.search_m) AS nearby
    FROM unnest(p_sources) AS x(id)
    JOIN public.road_network_nodes n ON n.osm_node_id = x.id
    CROSS JOIN anchor a
    WHERE a.search_m IS NOT NULL AND n.active_flag AND n.network_snapshot_id = p_snapshot
  ), targets AS MATERIALIZED (
    SELECT DISTINCT n.osm_node_id, n.component_id, extensions.ST_DWithin(n.geog, a.geog, a.search_m) AS nearby
    FROM unnest(p_targets) AS x(id)
    JOIN public.road_network_nodes n ON n.osm_node_id = x.id
    CROSS JOIN anchor a
    WHERE a.search_m IS NOT NULL AND n.active_flag AND n.network_snapshot_id = p_snapshot
  ), costs AS MATERIALIZED (
    SELECT c.*
    FROM anchor a
    CROSS JOIN LATERAL public.geolock_road_costs(
      ARRAY(SELECT s.osm_node_id FROM sources s WHERE s.nearby),
      ARRAY(SELECT t.osm_node_id FROM targets t WHERE t.nearby),
      a.latitude, a.longitude, a.search_m
    ) c
    WHERE a.search_m IS NOT NULL
  )
  SELECT s.osm_node_id, t.osm_node_id, c.road_km,
         CASE WHEN c.road_km IS NOT NULL AND c.road_km * 1000 <= p_radius THEN 'ELIGIBLE'
              WHEN s.component_id IS NULL OR t.component_id IS NULL THEN NULL
              WHEN s.component_id <> t.component_id THEN 'ROUTE_UNAVAILABLE'
              ELSE 'OUTSIDE_GEOFENCE' END
  FROM sources s CROSS JOIN targets t
  LEFT JOIN costs c ON c.source_node = s.osm_node_id AND c.target_node = t.osm_node_id
$$;


--
-- Name: claim_eligibility_search_radius(text, integer); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.claim_eligibility_search_radius(p_snapshot text, p_radius integer) RETURNS double precision
    LANGUAGE sql STABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
  -- NEW PROJECT: not bound to any frozen graph yet. Returns no row, so claim eligibility fails
  -- closed (ELIGIBILITY_UNDETERMINED) until 08b_bind_claim_eligibility_to_new_graph.sql runs.
  SELECT p_radius::double precision * 1.02 WHERE false AND p_snapshot IS NOT NULL
$$;


--
-- Name: close_collected(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.close_collected(p_route uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM routing_private.items x WHERE x.route_id=p_route AND NOT routing_private.is_detached(p_route,x.task_id))
 OR EXISTS(SELECT 1 FROM routing_private.items i JOIN public.pickup_tasks t USING(task_id)
 JOIN public.donation_claims c USING(claim_id) JOIN public.claim_leases le USING(claim_id)
 WHERE i.route_id=p_route AND NOT routing_private.is_detached(p_route,i.task_id) AND (t.task_status<>'COLLECTED' OR c.claim_status<>'COMPLETED' OR le.lease_status<>'COMPLETED'))
 THEN RAISE EXCEPTION 'ROUTE_HAS_UNRESOLVED_TASKS'; END IF;
 DELETE FROM public.active_task_route_assignments WHERE route_id=p_route; -- detached tasks are never assigned here
 UPDATE public.pickup_routes SET route_status='COMPLETED' WHERE route_id=p_route;
 UPDATE routing_private.items SET released_at=coalesce(released_at,clock_timestamp()) WHERE route_id=p_route;
 UPDATE routing_private.bindings SET closed_at=coalesce(closed_at,clock_timestamp()) WHERE route_id=p_route;
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,outcome,details)
 VALUES(auth.uid(),'NGO','ROUTE',p_route,'CLOSE_COLLECTED_ROUTE','SUCCESS',jsonb_build_object('assignments_cleared',true));
END $$;


--
-- Name: coord_blocker(uuid, boolean); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_blocker(p_claim uuid, p_handover boolean) RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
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
END $$;


--
-- Name: coord_can_cancel(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_can_cancel(p_route uuid) RETURNS boolean
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE b routing_private.bindings%rowtype; x record; n int:=0; BEGIN
 SELECT * INTO b FROM routing_private.bindings WHERE route_id=p_route AND ngo_id=auth.uid();
 IF NOT FOUND OR b.closed_at IS NOT NULL OR routing_private.has_recorded_pickup(p_route)
 OR NOT EXISTS(SELECT 1 FROM public.pickup_routes WHERE route_id=p_route AND route_status='AUTHORISED' AND ngo_user_id=b.ngo_id)
 OR EXISTS(SELECT 1 FROM resolution_private.cases WHERE route_id=p_route AND status IN('AWAITING_EVIDENCE','MANUAL_REVIEW'))
 OR EXISTS(SELECT 1 FROM resolution_private.incidents i JOIN resolution_private.cases c USING(case_id) WHERE c.route_id=p_route) THEN RETURN false; END IF;
 FOR x IN SELECT i.*,t.task_status,t.claim_id,c.claim_status,le.lease_status,le.expires_at FROM routing_private.items i LEFT JOIN public.pickup_tasks t USING(task_id) LEFT JOIN public.donation_claims c USING(claim_id) LEFT JOIN public.claim_leases le USING(claim_id) WHERE route_id=p_route LOOP
  n:=n+1;
  IF EXISTS(SELECT 1 FROM public.audit_events WHERE claim_id=x.claim_id AND event_type='START_PICKUP' AND outcome='SUCCESS') THEN RETURN false; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.pickup_route_stops WHERE route_id=p_route AND task_id=x.task_id AND stop_order=x.ordinal AND ngo_user_id=b.ngo_id) THEN RETURN false; END IF;
  IF x.released_at IS NOT NULL THEN
   IF routing_private.coord_safe_released(p_route,x.task_id) IS DISTINCT FROM true OR EXISTS(SELECT 1 FROM public.active_task_route_assignments WHERE task_id=x.task_id) THEN RETURN false; END IF;
  ELSE
   IF x.task_status IS DISTINCT FROM 'PLANNED' OR x.claim_status IS DISTINCT FROM 'ACTIVE' OR x.lease_status IS DISTINCT FROM 'ACTIVE' OR x.expires_at IS NULL OR x.expires_at<=statement_timestamp()
   OR routing_private.task_digest(routing_private.observe_task(x.task_id)) IS DISTINCT FROM x.observation_digest THEN RETURN false; END IF;
  END IF;
 END LOOP;
 RETURN n>0 AND n=(SELECT count(*) FROM public.pickup_route_stops WHERE route_id=p_route);
END $$;


--
-- Name: coord_can_review(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_can_review(p_claim uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT EXISTS(SELECT 1 FROM public.claim_reconciliation_cases rc JOIN public.donation_claims c USING(claim_id)
 WHERE rc.claim_id=p_claim AND rc.resolved_at IS NULL AND rc.case_status IN('OPEN','MANUAL_REVIEW') AND rc.review_requested_by IS NULL
 AND ((routing_private.coord_votes(p_claim)->>'count'='2' AND routing_private.coord_votes(p_claim)->>'valid'='2')
 OR (rc.evidence_round>1 AND rc.review_context IS DISTINCT FROM routing_private.coord_context(p_claim)
 AND EXISTS(SELECT 1 FROM public.claim_reconciliation_evidence e WHERE e.case_id=rc.case_id AND e.evidence_round=rc.evidence_round-1 AND e.actor_user_id=c.ngo_user_id)
 AND EXISTS(SELECT 1 FROM public.claim_reconciliation_evidence e WHERE e.case_id=rc.case_id AND e.evidence_round=rc.evidence_round-1 AND e.actor_user_id=routing_private.coord_counterpart(p_claim)))))
$$;


--
-- Name: coord_checkpoint(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_checkpoint(p_route uuid) RETURNS timestamp with time zone
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT max(a.occurred_at) FROM public.audit_events a JOIN routing_private.bindings b ON b.route_id=a.entity_id JOIN public.vehicles v ON v.vehicle_id=b.vehicle_id
 WHERE a.entity_type='ROUTE' AND a.entity_id=p_route AND a.event_type='VEHICLE_AT_DEPOT_CHECKPOINT' AND a.outcome='SUCCESS'
 AND a.actor_user_id=b.ngo_id AND a.details->>'depot'=v.depot_road_node_id AND a.details->>'vehicle_version'=v.vehicle_version::text
$$;


--
-- Name: coord_checkpoint_required(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_checkpoint_required(p_route uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT coalesce((SELECT max(released_at) FROM routing_private.items WHERE route_id=p_route AND consumed_at IS NOT NULL AND collected_at IS NULL),'-infinity')
 > greatest(coalesce(routing_private.coord_checkpoint(p_route),'-infinity'),coalesce((SELECT max(collected_at) FROM routing_private.items WHERE route_id=p_route),'-infinity'))
$$;


--
-- Name: coord_context(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_context(p_claim uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT routing_private.task_digest(routing_private.observe_task(t.task_id)) FROM public.pickup_tasks t WHERE t.claim_id=p_claim
$$;


--
-- Name: coord_counterpart(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_counterpart(p_claim uuid) RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT CASE WHEN l.source_type='DIRECT_DONATION' THEN d.donor_user_id ELSE h.admin_user_id END
 FROM public.donation_claims c JOIN public.listings l USING(listing_id) LEFT JOIN public.donations d USING(donation_id)
 LEFT JOIN public.hub_batches hb USING(batch_id) LEFT JOIN public.community_hubs h USING(hub_id) WHERE c.claim_id=p_claim
$$;


--
-- Name: coord_decide(uuid, uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_decide(p_claim uuid, p_request uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE c public.donation_claims%rowtype; le public.claim_leases%rowtype; l public.listings%rowtype; t public.pickup_tasks%rowtype;
 rc public.claim_reconciliation_cases%rowtype; i routing_private.items%rowtype; v jsonb; blocked text; yes boolean; expected text; reason text; did uuid;
BEGIN
 SELECT * INTO STRICT rc FROM public.claim_reconciliation_cases WHERE claim_id=p_claim FOR UPDATE;
 IF rc.resolved_at IS NOT NULL THEN RETURN jsonb_build_object('outcome','SUCCESS','claim_id',p_claim,'case_id',rc.case_id,'case_status',rc.case_status); END IF;
 SELECT * INTO STRICT c FROM public.donation_claims WHERE claim_id=p_claim FOR UPDATE;
 SELECT * INTO STRICT le FROM public.claim_leases WHERE claim_id=p_claim FOR UPDATE;
 SELECT * INTO STRICT l FROM public.listings WHERE listing_id=c.listing_id FOR UPDATE;
 SELECT * INTO STRICT t FROM public.pickup_tasks WHERE claim_id=p_claim FOR UPDATE;
 v:=routing_private.coord_votes(p_claim); yes:=(v->>'yes')::int=2;
 blocked:=routing_private.coord_blocker(p_claim,yes);
 IF blocked IS NOT NULL THEN
  IF blocked<>'AWAITING_COUNTERPART' THEN UPDATE public.claim_reconciliation_cases SET case_status='MANUAL_REVIEW',resolution_reason=blocked WHERE case_id=rc.case_id; END IF;
  RETURN jsonb_build_object('outcome',CASE WHEN blocked='AWAITING_COUNTERPART' THEN 'AWAITING_COUNTERPART' ELSE 'RECONCILIATION_REQUIRED' END,'reason_code',blocked,'claim_id',p_claim,'case_id',rc.case_id);
 END IF;
 IF NOT public.geolock_lock_listing_donations(l.listing_id,ARRAY['CLAIMED','PICKUP_IN_PROGRESS','COLLECTED']) THEN RAISE EXCEPTION 'SOURCE_LOCK_CONFLICT'; END IF;
 SELECT * INTO i FROM routing_private.items WHERE task_id=t.task_id AND released_at IS NULL;
 IF yes THEN
  -- Preserve the existing participant collection permit/finish contract.
  IF l.source_type='DIRECT_DONATION' THEN
   UPDATE public.donations SET donation_status='COLLECTED' WHERE donation_id=l.donation_id AND donation_status='PICKUP_IN_PROGRESS';
  ELSE
   UPDATE public.donations SET donation_status='COLLECTED' WHERE donation_id IN(SELECT donation_id FROM public.hub_batch_members WHERE batch_id=l.batch_id AND membership_status='ACTIVE') AND donation_status='PICKUP_IN_PROGRESS';
   UPDATE public.hub_inventory SET inventory_status='COLLECTED' WHERE donation_id IN(SELECT donation_id FROM public.hub_batch_members WHERE batch_id=l.batch_id AND membership_status='ACTIVE');
   UPDATE public.hub_batches SET batch_status='COLLECTED' WHERE batch_id=l.batch_id;
  END IF;
  PERFORM routing_private.permit_reconciled_collection(p_claim);
  UPDATE public.pickup_tasks SET task_status='COLLECTED' WHERE task_id=t.task_id;
  UPDATE public.donation_claims SET claim_status='COMPLETED',closed_at=clock_timestamp(),close_reason='RECONCILED_HANDOVER_CONFIRMED' WHERE claim_id=p_claim;
  UPDATE public.claim_leases SET lease_status='COMPLETED',closed_at=clock_timestamp() WHERE claim_id=p_claim;
  UPDATE public.listings SET listing_status='CLOSED',listing_version=listing_version+1 WHERE listing_id=l.listing_id;
  UPDATE public.claim_reconciliation_cases SET case_status='RESOLVED_COLLECTED',resolved_at=clock_timestamp(),resolution_reason='BOTH_PARTIES_CONFIRMED_HANDOVER' WHERE case_id=rc.case_id;
  PERFORM routing_private.finish_reconciled_collection(p_claim);
 ELSE
  reason:=CASE WHEN t.task_status='DISPATCHED' THEN 'RECONCILED_STARTED_NO_HANDOVER' ELSE 'RECONCILED_NO_HANDOVER' END;
  IF i.task_id IS NOT NULL THEN
   INSERT INTO routing_private.deferred_stops(route_id,task_id,claim_id,ngo_id,request_id,reason)
   VALUES(i.route_id,i.task_id,p_claim,c.ngo_user_id,p_request,'RECONCILIATION_REQUIRED') ON CONFLICT(route_id,task_id) DO NOTHING;
  END IF;
  INSERT INTO routing_private.deferred_release_permits(task_id,transaction_id) VALUES(t.task_id,pg_current_xact_id()) ON CONFLICT DO NOTHING;
  expected:=CASE WHEN t.task_status='DISPATCHED' THEN 'PICKUP_IN_PROGRESS' ELSE 'CLAIMED' END;
  -- The guard checks the same validated permit/evidence while all source rows
  -- are still in their pre-transition states; batch members are locked together.
  PERFORM public.geolock_transition_listing_donations(l.listing_id,expected,CASE WHEN l.source_type='DIRECT_DONATION' THEN 'AVAILABLE' ELSE 'BATCHED' END,p_claim,p_request,reason);
  UPDATE public.pickup_tasks SET task_status='STALE' WHERE task_id=t.task_id;
  UPDATE public.donation_claims SET claim_status='RELEASED',closed_at=clock_timestamp(),close_reason=reason WHERE claim_id=p_claim;
  UPDATE public.claim_leases SET lease_status='RELEASED',closed_at=clock_timestamp(),release_reason=reason WHERE claim_id=p_claim;
  DELETE FROM public.active_task_route_assignments WHERE task_id=t.task_id AND (i.route_id IS NULL OR route_id=i.route_id);
  UPDATE routing_private.items SET release_xid=pg_current_xact_id(),released_at=clock_timestamp() WHERE route_id=i.route_id AND task_id=t.task_id;
  UPDATE routing_private.deferred_stops SET status='RESOLVED_UNCOLLECTED',resolved_at=clock_timestamp() WHERE route_id=i.route_id AND task_id=t.task_id AND status='DEFERRED';
  UPDATE public.listings SET listing_status=CASE WHEN routing_private.coord_listing_window_valid(l.listing_id) THEN 'AVAILABLE' ELSE 'CLOSED' END,listing_version=listing_version+1 WHERE listing_id=l.listing_id;
  UPDATE public.claim_reconciliation_cases SET case_status='RESOLVED_RELEASED',resolved_at=clock_timestamp(),resolution_reason='BOTH_PARTIES_CONFIRMED_NO_HANDOVER' WHERE case_id=rc.case_id;
 END IF;
 INSERT INTO public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,claim_id,lease_id,outcome,reason_code,details)
 VALUES(auth.uid(),(SELECT role FROM public.user_profiles WHERE user_id=auth.uid()),'CLAIM',p_claim,'RECONCILIATION_RESOLVED',p_claim,le.lease_id,'SUCCESS',coalesce(reason,'RECONCILED_HANDOVER_CONFIRMED'),jsonb_build_object('case_id',rc.case_id,'evidence_round',rc.evidence_round,'pickup_started',t.task_status='DISPATCHED','handover_confirmed',yes));
 RETURN jsonb_build_object('outcome','SUCCESS','claim_id',p_claim,'case_id',rc.case_id,'claim_status',CASE WHEN yes THEN 'COMPLETED' ELSE 'RELEASED' END,'reason_code',coalesce(reason,'RECONCILED_HANDOVER_CONFIRMED'));
END $$;


--
-- Name: coord_expired_released_listing(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_expired_released_listing(p_listing uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT EXISTS(SELECT 1 FROM public.listings l JOIN public.donation_claims c USING(listing_id)
 JOIN public.claim_leases le USING(claim_id) JOIN public.pickup_tasks t USING(claim_id) JOIN public.claim_reconciliation_cases rc USING(claim_id)
 WHERE l.listing_id=p_listing AND l.listing_status='CLOSED' AND NOT routing_private.coord_listing_window_valid(l.listing_id)
 AND c.claim_status='RELEASED' AND le.lease_status='RELEASED' AND t.task_status='STALE'
 AND c.close_reason IN('RECONCILED_NO_HANDOVER','RECONCILED_STARTED_NO_HANDOVER') AND le.release_reason=c.close_reason
 AND rc.case_status='RESOLVED_RELEASED' AND rc.resolved_at IS NOT NULL AND rc.resolution_reason='BOTH_PARTIES_CONFIRMED_NO_HANDOVER'
 AND routing_private.coord_votes(c.claim_id)->>'count'='2' AND routing_private.coord_votes(c.claim_id)->>'valid'='2' AND routing_private.coord_votes(c.claim_id)->>'yes'='0')
$$;


--
-- Name: coord_immutable_evidence(); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_immutable_evidence() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$ BEGIN
 IF TG_OP='DELETE' THEN RAISE EXCEPTION 'CLAIM_EVIDENCE_IMMUTABLE'; END IF;
 IF (to_jsonb(NEW)-'response') IS DISTINCT FROM (to_jsonb(OLD)-'response') OR (OLD.response IS NOT NULL AND NEW.response IS DISTINCT FROM OLD.response)
 THEN RAISE EXCEPTION 'CLAIM_EVIDENCE_IMMUTABLE'; END IF; RETURN NEW;
END $$;


--
-- Name: coord_listing_window_valid(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_listing_window_valid(p_listing uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT EXISTS(SELECT 1 FROM public.listings l WHERE l.listing_id=p_listing AND (l.listing_expires_at IS NULL OR l.listing_expires_at>statement_timestamp())
 AND NOT EXISTS(SELECT 1 FROM public.donations d WHERE (d.donation_id=l.donation_id OR EXISTS(SELECT 1 FROM public.hub_batch_members m WHERE m.batch_id=l.batch_id AND m.donation_id=d.donation_id AND m.membership_status='ACTIVE')) AND d.availability_end<=statement_timestamp()))
$$;


--
-- Name: coord_location_allowed(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_location_allowed(p_claim uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT EXISTS(SELECT 1 FROM public.donation_claims c JOIN public.claim_leases le USING(claim_id)
 JOIN public.listings l USING(listing_id) JOIN public.ngo_profiles n ON n.user_id=c.ngo_user_id
 WHERE c.claim_id=p_claim AND c.ngo_user_id=auth.uid() AND n.active_flag
 AND c.claim_status='ACTIVE' AND le.lease_status='ACTIVE' AND le.expires_at>statement_timestamp()
 AND l.listing_status='CLAIMED' AND (l.listing_expires_at IS NULL OR l.listing_expires_at>statement_timestamp()))
$$;


--
-- Name: coord_release_allowed(uuid, text); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_release_allowed(p_donation uuid, p_target text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT EXISTS(SELECT 1 FROM routing_private.deferred_release_permits p JOIN public.pickup_tasks t USING(task_id)
 JOIN public.listings l USING(listing_id) JOIN public.donations d ON d.donation_id=p_donation
 WHERE p.transaction_id=pg_current_xact_id() AND routing_private.reconciliation_participant(t.claim_id)
 AND ((l.source_type='DIRECT_DONATION' AND l.donation_id=d.donation_id AND p_target='AVAILABLE') OR
 (l.source_type='HUB_BATCH' AND p_target='BATCHED' AND EXISTS(SELECT 1 FROM public.hub_batch_members m WHERE m.batch_id=l.batch_id AND m.donation_id=d.donation_id AND m.membership_status='ACTIVE')))
 AND routing_private.coord_votes(t.claim_id)->>'count'='2' AND routing_private.coord_votes(t.claim_id)->>'valid'='2' AND routing_private.coord_votes(t.claim_id)->>'yes'='0')
$$;


--
-- Name: coord_route_kind(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_route_kind(p_route uuid) RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE x record; n int:=0; collected int:=0; detached int:=0; BEGIN
 IF EXISTS(SELECT 1 FROM resolution_private.cases WHERE route_id=p_route AND status IN('AWAITING_EVIDENCE','MANUAL_REVIEW'))
 OR EXISTS(SELECT 1 FROM resolution_private.incidents i JOIN resolution_private.cases c USING(case_id) WHERE c.route_id=p_route) THEN RETURN NULL; END IF;
 FOR x IN SELECT i.*,t.task_status,t.claim_id,c.claim_status,le.lease_status FROM routing_private.items i LEFT JOIN public.pickup_tasks t USING(task_id) LEFT JOIN public.donation_claims c USING(claim_id) LEFT JOIN public.claim_leases le USING(claim_id) WHERE route_id=p_route LOOP
  -- Phase 2: a protected detachment returned this pickup to its NGO; it is no
  -- longer part of this route's outcome (its claim stayed ACTIVE).
  IF routing_private.is_detached(p_route,x.task_id) THEN detached:=detached+1; CONTINUE; END IF;
  n:=n+1;
  IF NOT EXISTS(SELECT 1 FROM public.pickup_route_stops s JOIN routing_private.bindings b USING(route_id) WHERE s.route_id=p_route AND s.task_id=x.task_id AND s.stop_order=x.ordinal AND s.ngo_user_id=b.ngo_id) THEN RETURN NULL; END IF;
  IF EXISTS(SELECT 1 FROM public.claim_reconciliation_cases WHERE claim_id=x.claim_id AND case_status IN('OPEN','MANUAL_REVIEW')) THEN RETURN NULL; END IF;
  IF x.collected_at IS NOT NULL AND x.task_status='COLLECTED' AND x.claim_status='COMPLETED' AND x.lease_status='COMPLETED' THEN collected:=collected+1;
  ELSIF routing_private.coord_safe_released(p_route,x.task_id) IS DISTINCT FROM true THEN RETURN NULL; END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM public.active_task_route_assignments a WHERE (a.route_id=p_route AND NOT EXISTS(SELECT 1 FROM routing_private.items i WHERE i.route_id=p_route AND i.task_id=a.task_id)) OR (a.route_id<>p_route AND a.task_id IN(SELECT i2.task_id FROM routing_private.items i2 WHERE i2.route_id=p_route AND NOT routing_private.is_detached(p_route,i2.task_id)))) THEN RETURN NULL; END IF;
 IF n=0 OR n<>(SELECT count(*) FROM public.pickup_route_stops WHERE route_id=p_route) THEN RETURN NULL; END IF;
 IF collected=n THEN RETURN 'COLLECTED'; ELSIF collected=0 THEN RETURN 'NO_COLLECTION'; ELSE RETURN 'MIXED_OUTCOME'; END IF;
END $$;


--
-- Name: coord_safe_released(uuid, uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_safe_released(p_route uuid, p_task uuid) RETURNS boolean
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE x record; v jsonb; BEGIN
 SELECT t.claim_id,t.task_status,c.claim_status,c.close_reason,c.closed_at,c.ngo_user_id,le.lease_id,le.lease_status,le.release_reason,le.expires_at,le.closed_at lease_closed_at,
 i.released_at,i.collected_at,ds.status deferred_status,ds.claim_id deferred_claim,ds.ngo_id,b.ngo_id owner_id
 INTO x FROM routing_private.items i JOIN routing_private.bindings b USING(route_id) LEFT JOIN public.pickup_tasks t USING(task_id)
 LEFT JOIN public.donation_claims c USING(claim_id) LEFT JOIN public.claim_leases le USING(claim_id)
 LEFT JOIN routing_private.deferred_stops ds USING(route_id,task_id) WHERE i.route_id=p_route AND i.task_id=p_task;
 IF NOT FOUND OR x.claim_id IS NULL OR x.lease_id IS NULL OR x.task_status IS DISTINCT FROM 'STALE' OR x.claim_status IS DISTINCT FROM 'RELEASED'
 OR x.lease_status IS DISTINCT FROM 'RELEASED' OR x.released_at IS NULL OR x.collected_at IS NOT NULL OR x.closed_at IS NULL OR x.lease_closed_at IS NULL
 OR EXISTS(SELECT 1 FROM public.active_task_route_assignments WHERE task_id=p_task) OR x.ngo_user_id IS DISTINCT FROM x.owner_id OR x.deferred_status IS DISTINCT FROM 'RESOLVED_UNCOLLECTED' OR x.deferred_claim IS DISTINCT FROM x.claim_id OR x.ngo_id IS DISTINCT FROM x.owner_id
 OR EXISTS(SELECT 1 FROM public.claim_reconciliation_cases WHERE claim_id=x.claim_id AND case_status IN('OPEN','MANUAL_REVIEW'))
 OR EXISTS(SELECT 1 FROM public.audit_events WHERE claim_id=x.claim_id AND outcome='SUCCESS' AND (event_type='COMPLETE_PICKUP' OR resulting_state IN('COLLECTED','COMPLETED'))) THEN RETURN false; END IF;
 IF x.close_reason='EXPIRED_SAFE_RELEASE' AND x.release_reason=x.close_reason THEN
  RETURN x.expires_at<=x.lease_closed_at AND NOT EXISTS(SELECT 1 FROM public.claim_reconciliation_cases WHERE claim_id=x.claim_id)
   AND EXISTS(SELECT 1 FROM public.audit_events WHERE claim_id=x.claim_id AND lease_id=x.lease_id AND event_type='LEASE_RECOVERY' AND reason_code='EXPIRED_SAFE_RELEASE' AND resulting_state='RELEASED' AND outcome='SUCCESS');
 END IF;
 v:=routing_private.coord_votes(x.claim_id);
 RETURN x.close_reason IN('RECONCILED_NO_HANDOVER','RECONCILED_STARTED_NO_HANDOVER') AND x.release_reason=x.close_reason
  AND v->>'count'='2' AND v->>'valid'='2' AND v->>'yes'='0'
  AND EXISTS(SELECT 1 FROM public.claim_reconciliation_cases WHERE claim_id=x.claim_id AND case_status='RESOLVED_RELEASED' AND resolved_at IS NOT NULL AND resolution_reason='BOTH_PARTIES_CONFIRMED_NO_HANDOVER');
END $$;


--
-- Name: coord_snapshot_for_client(jsonb); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_snapshot_for_client(p_snapshot jsonb) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT p_snapshot || jsonb_build_object('client_projection',true,'body',
  (p_snapshot->'body') || jsonb_build_object('observations',coalesce((
   SELECT jsonb_agg(o.value ORDER BY o.ordinality) FROM jsonb_array_elements(p_snapshot->'body'->'observations') WITH ORDINALITY o
   JOIN public.pickup_tasks t ON t.task_id=(o.value->'task'->>'task_id')::uuid
   WHERE t.ngo_user_id=auth.uid() AND t.task_status IN('CONFIRMED','PLANNED','DISPATCHED')
   AND t.claim_id=(o.value->'claim'->>'claim_id')::uuid
   AND routing_private.coord_location_allowed(t.claim_id)), '[]'::jsonb)))
$$;


--
-- Name: coord_votes(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.coord_votes(p_claim uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT jsonb_build_object('count',count(e.request_id),'yes',count(*) FILTER(WHERE e.handover_confirmed),
 'valid',count(*) FILTER(WHERE (e.actor_user_id=c.ngo_user_id AND u.role='NGO') OR
   (e.actor_user_id=routing_private.coord_counterpart(p_claim) AND u.role=CASE WHEN rc.source_type='DIRECT_DONATION' THEN 'DONOR' ELSE 'HUB_ADMIN' END)))
 FROM public.claim_reconciliation_cases rc JOIN public.donation_claims c USING(claim_id)
 LEFT JOIN public.claim_reconciliation_evidence e ON e.case_id=rc.case_id AND e.evidence_round=rc.evidence_round
 LEFT JOIN public.user_profiles u ON u.user_id=e.actor_user_id WHERE rc.claim_id=p_claim
$$;


--
-- Name: finish_reconciled_collection(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.finish_reconciled_collection(p_claim uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE tid uuid;
BEGIN
 IF NOT routing_private.reconciliation_participant(p_claim) THEN RAISE EXCEPTION 'RECONCILIATION_PARTICIPANT_ONLY'; END IF;
 SELECT t.task_id INTO tid FROM public.pickup_tasks t
 JOIN public.donation_claims c USING(claim_id) JOIN public.claim_leases le USING(claim_id)
 JOIN public.claim_reconciliation_cases rc USING(claim_id)
 WHERE t.claim_id=p_claim AND t.task_status='COLLECTED' AND c.claim_status='COMPLETED'
 AND le.lease_status='COMPLETED' AND rc.case_status='RESOLVED_COLLECTED';
 IF tid IS NULL THEN RAISE EXCEPTION 'RECONCILIATION_NOT_RESOLVED_COLLECTED'; END IF;
 UPDATE routing_private.items SET collected_at=coalesce(collected_at,clock_timestamp())
 WHERE task_id=tid AND released_at IS NULL AND complete_xid=pg_current_xact_id();
 IF EXISTS(SELECT 1 FROM routing_private.items WHERE task_id=tid AND released_at IS NULL AND collected_at IS NULL)
 THEN RAISE EXCEPTION 'RECONCILIATION_ROUTE_BOOKKEEPING_FAILED'; END IF;
 -- No assignment deletion, route closure, vehicle edit, release or dispatch.
END $$;


--
-- Name: freeze_network(); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.freeze_network() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ BEGIN
 IF EXISTS(SELECT 1 FROM routing_private.graphs) THEN RAISE EXCEPTION 'GRAPH_REVISION_FROZEN'; END IF;
 IF TG_LEVEL='STATEMENT' THEN RETURN NULL; END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF; RETURN NEW;
END $$;


--
-- Name: guard_deferred_transition(); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.guard_deferred_transition() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN
 IF TG_OP='DELETE' THEN RAISE EXCEPTION 'DEFERRED_PICKUP_HISTORY_IMMUTABLE'; END IF;
 IF ROW(NEW.route_id,NEW.task_id,NEW.claim_id,NEW.ngo_id,NEW.request_id,NEW.reason,NEW.deferred_at)
     IS DISTINCT FROM ROW(OLD.route_id,OLD.task_id,OLD.claim_id,OLD.ngo_id,OLD.request_id,OLD.reason,OLD.deferred_at)
  OR OLD.status<>'DEFERRED' OR NEW.status NOT IN('RESOLVED_COLLECTED','RESOLVED_UNCOLLECTED')
  OR NEW.resolved_at IS NULL THEN RAISE EXCEPTION 'INVALID_DEFERRED_PICKUP_TRANSITION'; END IF;
 RETURN NEW;
END $$;


--
-- Name: has_recorded_pickup(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.has_recorded_pickup(p_route uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT EXISTS(SELECT 1 FROM routing_private.bindings WHERE route_id=p_route AND started_at IS NOT NULL) OR EXISTS(SELECT 1 FROM routing_private.items WHERE route_id=p_route AND (consumed_at IS NOT NULL OR collected_at IS NOT NULL))
$$;


--
-- Name: hash(jsonb); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.hash(p jsonb) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ SELECT encode(sha256(convert_to(p::text,'UTF8')),'hex') $$;


--
-- Name: is_detached(uuid, uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.is_detached(p_route uuid, p_task uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT EXISTS(SELECT 1 FROM routing_private.detached_stops d JOIN routing_private.items i USING(route_id,task_id)
   WHERE d.route_id=p_route AND d.task_id=p_task AND i.released_at IS NOT NULL
     AND i.consumed_at IS NULL AND i.collected_at IS NULL)
$$;


--
-- Name: legacy_complete_pickup(uuid, boolean); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.legacy_complete_pickup(p_claim uuid, p_handover_confirmed boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
declare v_actor uuid:=auth.uid();v_c public.donation_claims%rowtype;
 v_l public.listings%rowtype;v_lease public.claim_leases%rowtype;
begin
 select * into v_c from public.donation_claims where claim_id=p_claim for update;
 if not found or v_c.ngo_user_id is distinct from v_actor or v_c.claim_status<>'ACTIVE'
 then raise exception 'NOT_ACTIVE_CLAIM_HOLDER'; end if;
 select * into v_lease from public.claim_leases where claim_id=p_claim for update;
 if not found or v_lease.lease_status<>'ACTIVE' or v_lease.expires_at<=clock_timestamp()
 then raise exception 'STALE_OR_EXPIRED_LEASE'; end if;
 if p_handover_confirmed is distinct from true then raise exception 'HANDOVER_NOT_CONFIRMED'; end if;
 select * into v_l from public.listings where listing_id=v_c.listing_id for update;
 if v_l.listing_status<>'CLAIMED' then raise exception 'LISTING_NOT_CLAIMED'; end if;
 update public.pickup_tasks set task_status='COLLECTED'
 where claim_id=p_claim and task_status='DISPATCHED';
 if not found then raise exception 'PICKUP_NOT_STARTED'; end if;
 perform public.geolock_transition_listing_donations(v_l.listing_id,'PICKUP_IN_PROGRESS','COLLECTED',p_claim,NULL,'PICKUP_COLLECTED');
 if v_l.source_type='HUB_BATCH' then
  update public.hub_inventory set inventory_status='COLLECTED'
  where donation_id in(select donation_id from public.hub_batch_members
    where batch_id=v_l.batch_id and membership_status='ACTIVE');
  update public.hub_batches set batch_status='COLLECTED' where batch_id=v_l.batch_id;
 end if;
 update public.listings set listing_status='CLOSED',listing_version=listing_version+1
 where listing_id=v_l.listing_id;
 update public.donation_claims set claim_status='COMPLETED',closed_at=clock_timestamp()
 where claim_id=p_claim;
 update public.claim_leases set lease_status='COMPLETED',closed_at=clock_timestamp()
 where claim_id=p_claim;
 insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
 claim_id,lease_id,requested_state,resulting_state,outcome)
 values(v_actor,'NGO','CLAIM',p_claim,'COMPLETE_PICKUP',p_claim,v_lease.lease_id,
 'COLLECTED','COLLECTED','SUCCESS');
end $$;


--
-- Name: legacy_start_pickup(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.legacy_start_pickup(p_claim uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
declare v_actor uuid:=auth.uid();v_c public.donation_claims%rowtype;
 v_l public.listings%rowtype;v_lease public.claim_leases%rowtype;
begin
 select * into v_c from public.donation_claims where claim_id=p_claim for update;
 if not found or v_c.ngo_user_id is distinct from v_actor or v_c.claim_status<>'ACTIVE'
 then raise exception 'NOT_ACTIVE_CLAIM_HOLDER'; end if;
 select * into v_lease from public.claim_leases where claim_id=p_claim for update;
 if not found or v_lease.lease_status<>'ACTIVE' or v_lease.expires_at<=clock_timestamp()
 then raise exception 'STALE_OR_EXPIRED_LEASE'; end if;
 select * into v_l from public.listings where listing_id=v_c.listing_id for update;
 if v_l.listing_status<>'CLAIMED' then raise exception 'LISTING_NOT_CLAIMED'; end if;
 update public.pickup_tasks set task_status='DISPATCHED'
 where claim_id=p_claim and task_status in ('CONFIRMED','PLANNED');
 if not found then raise exception 'PICKUP_TASK_NOT_DISPATCHABLE'; end if;
 perform public.geolock_transition_listing_donations(v_l.listing_id,'CLAIMED','PICKUP_IN_PROGRESS',p_claim,NULL,'PICKUP_STARTED');
 insert into public.audit_events(actor_user_id,actor_role,entity_type,entity_id,event_type,
 claim_id,lease_id,requested_state,resulting_state,outcome)
 values(v_actor,'NGO','CLAIM',p_claim,'START_PICKUP',p_claim,v_lease.lease_id,
 'PICKUP_IN_PROGRESS','PICKUP_IN_PROGRESS','SUCCESS');
end $$;


--
-- Name: lock_reconciliation_scope(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.lock_reconciliation_scope(p_claim uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE ngo uuid; rid uuid; ids uuid[]; owner_after uuid;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
 IF current_setting('transaction_isolation')<>'read committed' THEN RAISE EXCEPTION 'READ_COMMITTED_REQUIRED'; END IF;
 SELECT ngo_user_id INTO ngo FROM public.donation_claims WHERE claim_id=p_claim;
 IF NOT FOUND THEN RAISE EXCEPTION 'CLAIM_NOT_FOUND'; END IF;
 IF NOT routing_private.reconciliation_participant(p_claim) THEN RAISE EXCEPTION 'RECONCILIATION_PARTICIPANT_ONLY'; END IF;
 -- Same prefix as actor_lock, but donor/hub participants are allowed ONLY
 -- through the unchanged reconciliation authorization and evidence checks.
 PERFORM 1 FROM public.ngo_profiles WHERE user_id=ngo FOR SHARE;
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-ngo:'||ngo::text,0));
 SELECT ngo_user_id INTO owner_after FROM public.donation_claims WHERE claim_id=p_claim;
 IF owner_after IS DISTINCT FROM ngo THEN RAISE EXCEPTION 'RECONCILIATION_OWNER_CHANGED'; END IF;
 SELECT i.route_id INTO rid FROM routing_private.items i
 JOIN public.pickup_tasks t USING(task_id) WHERE t.claim_id=p_claim AND i.released_at IS NULL;
 IF rid IS NULL THEN
  PERFORM 1 FROM public.donation_claims WHERE claim_id=p_claim FOR UPDATE;
  RETURN;
 END IF;
 -- Exactly the managed route lock order: all claims, leases, listings,
 -- donations/inventory/hubs, then vehicle, route, tasks and binding.
 SELECT array_agg(task_id ORDER BY task_id) INTO ids FROM routing_private.items WHERE route_id=rid;
 PERFORM routing_private.lock_sources(ids);
 PERFORM 1 FROM public.vehicles WHERE vehicle_id=(SELECT vehicle_id FROM routing_private.bindings WHERE route_id=rid) FOR UPDATE;
 PERFORM 1 FROM public.pickup_routes WHERE route_id=rid FOR UPDATE;
 PERFORM 1 FROM public.pickup_tasks WHERE task_id=ANY(ids) ORDER BY task_id FOR UPDATE;
 PERFORM 1 FROM routing_private.bindings WHERE route_id=rid AND ngo_id=ngo FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'RECONCILIATION_ROUTE_BINDING_MISSING'; END IF;
END $$;


--
-- Name: bindings; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.bindings (
    route_id uuid NOT NULL,
    candidate_id uuid NOT NULL,
    ngo_id uuid NOT NULL,
    vehicle_id uuid NOT NULL,
    vehicle_version bigint NOT NULL,
    plan jsonb NOT NULL,
    departure_at timestamp with time zone NOT NULL,
    started_at timestamp with time zone,
    closed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);


--
-- Name: lock_route(uuid, boolean); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.lock_route(p_route uuid, p_active boolean DEFAULT true) RETURNS routing_private.bindings
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE b routing_private.bindings%rowtype; ids uuid[]; BEGIN
 SELECT * INTO STRICT b FROM routing_private.bindings WHERE route_id=p_route;
 PERFORM routing_private.actor_lock(b.ngo_id,p_active);
 SELECT array_agg(task_id ORDER BY task_id) INTO ids FROM routing_private.items WHERE route_id=p_route;
 PERFORM routing_private.lock_sources(ids);
 PERFORM 1 FROM public.vehicles WHERE vehicle_id=b.vehicle_id FOR UPDATE;
 PERFORM 1 FROM public.pickup_routes WHERE route_id=p_route FOR UPDATE;
 PERFORM 1 FROM public.pickup_tasks WHERE task_id=ANY(ids) ORDER BY task_id FOR UPDATE;
 SELECT * INTO STRICT b FROM routing_private.bindings WHERE route_id=p_route FOR UPDATE;
 RETURN b;
END $$;


--
-- Name: lock_route_for_recovery(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.lock_route_for_recovery(p_route uuid) RETURNS routing_private.bindings
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE b routing_private.bindings%rowtype; ids uuid[];
BEGIN
 IF current_setting('transaction_isolation')<>'read committed' THEN
  RAISE EXCEPTION 'READ_COMMITTED_REQUIRED';
 END IF;
 SELECT * INTO STRICT b FROM routing_private.bindings WHERE route_id=p_route;
 PERFORM 1 FROM public.ngo_profiles WHERE user_id=b.ngo_id FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'ROUTE_NGO_REQUIRED'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-ngo:'||b.ngo_id::text,0));
 SELECT array_agg(task_id ORDER BY task_id) INTO ids
   FROM routing_private.items WHERE route_id=p_route;
 PERFORM routing_private.lock_sources(ids);
 PERFORM 1 FROM public.vehicles WHERE vehicle_id=b.vehicle_id FOR UPDATE;
 PERFORM 1 FROM public.pickup_routes WHERE route_id=p_route FOR UPDATE;
 PERFORM 1 FROM public.pickup_tasks WHERE task_id=ANY(ids) ORDER BY task_id FOR UPDATE;
 SELECT * INTO STRICT b FROM routing_private.bindings WHERE route_id=p_route FOR UPDATE;
 RETURN b;
END $$;


--
-- Name: lock_sources(uuid[]); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.lock_sources(p_tasks uuid[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ DECLARE lid uuid; BEGIN
 PERFORM 1 FROM public.donation_claims c JOIN public.pickup_tasks t USING(claim_id)
 WHERE t.task_id=ANY(p_tasks) ORDER BY c.claim_id FOR UPDATE OF c;
 PERFORM 1 FROM public.claim_leases le JOIN public.pickup_tasks t USING(claim_id)
 WHERE t.task_id=ANY(p_tasks) ORDER BY le.lease_id FOR UPDATE OF le;
 PERFORM 1 FROM public.listings l JOIN public.pickup_tasks t USING(listing_id)
 WHERE t.task_id=ANY(p_tasks) ORDER BY l.listing_id FOR UPDATE OF l;
 FOR lid IN SELECT DISTINCT listing_id FROM public.pickup_tasks WHERE task_id=ANY(p_tasks) ORDER BY listing_id LOOP
  PERFORM public.geolock_lock_listing_donations(lid,ARRAY['CLAIMED','PICKUP_IN_PROGRESS','COLLECTED']);
 END LOOP;
 PERFORM 1 FROM public.community_hubs h WHERE h.hub_id IN(SELECT b.hub_id FROM public.hub_batches b JOIN public.listings l USING(batch_id)
 JOIN public.pickup_tasks t USING(listing_id) WHERE t.task_id=ANY(p_tasks)) ORDER BY h.hub_id FOR SHARE;
END $$;


--
-- Name: mark_deferred_collection(); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.mark_deferred_collection() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN
 IF NEW.collected_at IS NOT NULL AND OLD.collected_at IS NULL THEN
  UPDATE routing_private.deferred_stops SET status='RESOLVED_COLLECTED',resolved_at=clock_timestamp()
   WHERE route_id=NEW.route_id AND task_id=NEW.task_id AND status='DEFERRED';
 END IF;
 RETURN NEW;
END $$;


--
-- Name: network_digest(text, text); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.network_digest(p_table text, p_key text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $_$
DECLARE after_key bigint; last_key bigint; page_hash text; n bigint; total bigint:=0; chain text:=routing_private.hash('[]'::jsonb); BEGIN
 IF (p_table,p_key) NOT IN (('road_network_nodes','osm_node_id'),('road_network_edges','edge_id')) THEN RAISE EXCEPTION 'INVALID_GRAPH_RELATION'; END IF;
 LOOP
  EXECUTE format('SELECT routing_private.hash(coalesce(jsonb_agg(to_jsonb(t) ORDER BY %I),''[]'')),max(%I),count(*) FROM
   (SELECT * FROM public.%I WHERE $1 IS NULL OR %I>$1 ORDER BY %I LIMIT 10000) t',p_key,p_key,p_table,p_key,p_key)
   INTO page_hash,last_key,n USING after_key;
  EXIT WHEN n=0;
  chain:=routing_private.hash(jsonb_build_array(chain,page_hash,last_key,n)); total:=total+n; after_key:=last_key;
 END LOOP;
 RETURN jsonb_build_object('digest',chain,'count',total,'page_size',10000);
END $_$;


--
-- Name: ngo_observation(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.ngo_observation(p_ngo uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
 SELECT jsonb_build_object('user_id',user_id,'role',role,'active_flag',active_flag,'road_node_id',road_node_id,
 'location_verified_at',location_verified_at,'location_generation',location_generation,'latitude',latitude,'longitude',longitude)
 FROM public.ngo_profiles WHERE user_id=p_ngo $$;


--
-- Name: observe_task(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.observe_task(p_task uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
 SELECT jsonb_build_object('task',to_jsonb(t),'claim',to_jsonb(c),'lease',to_jsonb(le),'listing',to_jsonb(l),
 'has_route_assignment',EXISTS(SELECT 1 FROM public.active_task_route_assignments a WHERE a.task_id=t.task_id),
 'donations',(SELECT coalesce(jsonb_agg(jsonb_build_object('donation_id',d.donation_id,'donation_status',d.donation_status,
 'collection_path',d.collection_path,
 'pickup_road_node_id',d.pickup_road_node_id,'total_weight_kg',d.total_weight_kg,'availability_start',d.availability_start,
 'availability_end',d.availability_end,'updated_at',d.updated_at,'latitude',d.latitude,'longitude',d.longitude) ORDER BY d.donation_id),'[]') FROM public.donations d
 WHERE d.donation_id=l.donation_id OR d.donation_id IN(SELECT donation_id FROM public.hub_batch_members WHERE batch_id=l.batch_id AND membership_status='ACTIVE')),
 'batch',(SELECT to_jsonb(b) FROM public.hub_batches b WHERE b.batch_id=l.batch_id),
 'hub',(SELECT jsonb_build_object('hub_id',h.hub_id,'road_node_id',h.road_node_id,'latitude',h.latitude,'longitude',h.longitude,'active_flag',h.active_flag,'operating_hours',h.operating_hours)
 FROM public.community_hubs h JOIN public.hub_batches b ON b.hub_id=h.hub_id WHERE b.batch_id=l.batch_id),
 'inventory',(SELECT coalesce(jsonb_agg(to_jsonb(h) ORDER BY h.donation_id),'[]') FROM public.hub_inventory h WHERE h.donation_id IN
 (SELECT donation_id FROM public.hub_batch_members WHERE batch_id=l.batch_id AND membership_status='ACTIVE')))
 FROM public.pickup_tasks t JOIN public.donation_claims c ON c.claim_id=t.claim_id
 JOIN public.claim_leases le ON le.claim_id=c.claim_id JOIN public.listings l ON l.listing_id=t.listing_id
 WHERE t.task_id=p_task
$$;


--
-- Name: per_task_lease(jsonb); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.per_task_lease(p_policy jsonb) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT coalesce(p_policy->>'lease_admission' = 'PER_TASK_SERVICE_COMPLETION', false)
$$;


--
-- Name: permit_reconciled_collection(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.permit_reconciled_collection(p_claim uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE t public.pickup_tasks%rowtype; c public.donation_claims%rowtype;
 le public.claim_leases%rowtype; rc public.claim_reconciliation_cases%rowtype;
 counterpart uuid; lid uuid; rid uuid; expected_role text;
BEGIN
 IF NOT routing_private.reconciliation_participant(p_claim) THEN RAISE EXCEPTION 'RECONCILIATION_PARTICIPANT_ONLY'; END IF;
 SELECT * INTO STRICT c FROM public.donation_claims WHERE claim_id=p_claim;
 SELECT * INTO STRICT le FROM public.claim_leases WHERE claim_id=p_claim;
 SELECT * INTO STRICT t FROM public.pickup_tasks WHERE claim_id=p_claim;
 SELECT * INTO STRICT rc FROM public.claim_reconciliation_cases
  WHERE claim_id=p_claim AND case_status IN ('OPEN','MANUAL_REVIEW');
 IF c.claim_status<>'RECONCILIATION_REQUIRED' OR le.lease_status<>'RECONCILIATION_REQUIRED'
 OR t.task_status NOT IN ('DISPATCHED','COLLECTED') OR rc.listing_id IS DISTINCT FROM c.listing_id
 THEN RAISE EXCEPTION 'RECONCILIATION_COLLECTION_STATE_MISMATCH'; END IF;
 SELECT CASE WHEN l.source_type='DIRECT_DONATION' THEN d.donor_user_id ELSE h.admin_user_id END,
        CASE WHEN l.source_type='DIRECT_DONATION' THEN 'DONOR' ELSE 'HUB_ADMIN' END,l.listing_id
 INTO counterpart,expected_role,lid FROM public.listings l
 LEFT JOIN public.donations d ON d.donation_id=l.donation_id
 LEFT JOIN public.hub_batches b ON b.batch_id=l.batch_id
 LEFT JOIN public.community_hubs h ON h.hub_id=b.hub_id WHERE l.listing_id=c.listing_id;
 IF counterpart IS NULL OR counterpart=c.ngo_user_id
 OR (SELECT count(*) FROM public.claim_reconciliation_evidence WHERE case_id=rc.case_id AND evidence_round=rc.evidence_round)<>2
 OR (SELECT count(DISTINCT e.actor_user_id) FROM public.claim_reconciliation_evidence e
     JOIN public.user_profiles u ON u.user_id=e.actor_user_id
     WHERE e.case_id=rc.case_id AND e.evidence_round=rc.evidence_round AND e.handover_confirmed IS TRUE
     AND ((e.actor_user_id=c.ngo_user_id AND u.role='NGO')
       OR (e.actor_user_id=counterpart AND u.role=expected_role)))<>2
 THEN RAISE EXCEPTION 'VALIDATED_TWO_PARTY_HANDOVER_REQUIRED'; END IF;
 -- This hook runs only AFTER the original mixed-batch/custody checks and
 -- donation/inventory collection, immediately before its task UPDATE.
 IF EXISTS(SELECT 1 FROM public.listings l WHERE l.listing_id=lid AND l.source_type='DIRECT_DONATION'
   AND NOT EXISTS(SELECT 1 FROM public.donations d WHERE d.donation_id=l.donation_id AND d.donation_status='COLLECTED'))
 OR EXISTS(SELECT 1 FROM public.listings l JOIN public.hub_batch_members m ON m.batch_id=l.batch_id
   JOIN public.donations d ON d.donation_id=m.donation_id WHERE l.listing_id=lid AND m.membership_status='ACTIVE'
   AND d.donation_status<>'COLLECTED')
 THEN RAISE EXCEPTION 'RECONCILIATION_CUSTODY_NOT_COLLECTED'; END IF;
 SELECT route_id INTO rid FROM routing_private.items WHERE task_id=t.task_id AND released_at IS NULL;
 IF rid IS NOT NULL THEN
  IF NOT EXISTS(SELECT 1 FROM routing_private.items i JOIN routing_private.bindings b USING(route_id)
    JOIN public.pickup_routes r USING(route_id)
    WHERE i.route_id=rid AND i.task_id=t.task_id AND b.ngo_id=c.ngo_user_id
    AND b.closed_at IS NULL AND b.started_at IS NOT NULL AND i.consumed_at IS NOT NULL AND i.dispatch_xid IS NOT NULL
    AND r.ngo_user_id=b.ngo_id AND r.vehicle_id=b.vehicle_id AND r.validation_reference=b.candidate_id::text
    AND r.route_status='IN_PROGRESS') THEN RAISE EXCEPTION 'RECONCILIATION_ROUTE_REQUIRES_REVIEW'; END IF;
  UPDATE routing_private.items SET complete_xid=pg_current_xact_id() WHERE route_id=rid AND task_id=t.task_id;
 ELSIF t.task_status='DISPATCHED' THEN
  UPDATE routing_private.legacy_inflight SET complete_xid=pg_current_xact_id() WHERE task_id=t.task_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'RECONCILIATION_TASK_NOT_CAPTURED_AT_CUTOVER'; END IF;
 END IF;
END $$;


--
-- Name: permitted_pickup_interval(jsonb, timestamp with time zone, timestamp with time zone, numeric); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.permitted_pickup_interval(p jsonb, p_from timestamp with time zone, p_to timestamp with time zone, p_service numeric) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
 SELECT routing_private.permitted_pickup_interval(p, p_from, p_to, p_service, time '18:00')
$$;


--
-- Name: project_remaining(uuid, timestamp with time zone); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.project_remaining(p_route uuid, p_now timestamp with time zone) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE b routing_private.bindings%rowtype; s routing_private.snapshots%rowtype; m jsonb; pol jsonb; v public.vehicles%rowtype;
 per_task boolean; margin interval; i record; obs jsonb; win jsonb; node text; at_time timestamptz; arrive timestamptz; done timestamptz;
 origin timestamptz; finish timestamptz; lease_at timestamptz; stale boolean; ok boolean; reason text; stops jsonb:='[]'; all_ok boolean:=true;
 ret_ok boolean; lease_ok boolean:=true;
BEGIN
 SELECT * INTO b FROM routing_private.bindings WHERE route_id=p_route;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT sn.* INTO STRICT s FROM routing_private.candidates c JOIN routing_private.snapshots sn USING(snapshot_id) WHERE c.candidate_id=b.candidate_id;
 SELECT body INTO STRICT m FROM routing_private.matrices WHERE matrix_id=s.matrix_id;
 pol:=s.body->'policy'; per_task:=routing_private.per_task_lease(pol);
 margin:=make_interval(secs=>((pol->>'dispatch_margin_minutes')::numeric*60)::double precision);
 SELECT * INTO STRICT v FROM public.vehicles WHERE vehicle_id=b.vehicle_id;
 node:=v.depot_road_node_id;
 SELECT t.pickup_road_node_id INTO node FROM routing_private.items x JOIN public.pickup_tasks t USING(task_id)
 WHERE x.route_id=p_route AND x.collected_at IS NOT NULL ORDER BY ordinal DESC LIMIT 1;
 node:=coalesce(node,v.depot_road_node_id);
 IF routing_private.coord_checkpoint(p_route)>coalesce((SELECT max(collected_at) FROM routing_private.items WHERE route_id=p_route),'-infinity') THEN node:=v.depot_road_node_id; END IF;
 at_time:=p_now; origin:=coalesce(b.started_at,p_now);
 FOR i IN SELECT x.* FROM routing_private.items x WHERE x.route_id=p_route AND x.released_at IS NULL AND x.collected_at IS NULL
   AND NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=x.route_id AND d.task_id=x.task_id AND d.status='DEFERRED') ORDER BY x.ordinal LOOP
  obs:=routing_private.observe_task(i.task_id);
  -- A started stop is compared with the state its own dispatch produced: the
  -- CLAIMED -> PICKUP_IN_PROGRESS donation transition (and its updated_at) is
  -- expected, but only while every donation row is still the version written by
  -- the dispatch transaction (items.dispatch_xid). Any later write, even one that
  -- only bumps updated_at, keeps the strict comparison. Every other planned field
  -- must still match. Unstarted stops are compared exactly as before.
  stale:=routing_private.task_digest(CASE WHEN i.consumed_at IS NOT NULL
       AND routing_private.dispatch_untouched(obs,i.dispatch_xid)
     THEN routing_private.dispatched_observation(obs,routing_private.snapshot_task(s.body,i.task_id))
     ELSE obs END) IS DISTINCT FROM i.observation_digest
   OR NOT EXISTS(SELECT 1 FROM public.active_task_route_assignments WHERE task_id=i.task_id AND route_id=p_route);
  win:=routing_private.task_window(obs,s.cutoff,pol);
  IF i.consumed_at IS NOT NULL THEN
   -- Pickup in progress: expected completion from its actual dispatch time,
   -- never earlier than now. (check_remaining never reaches this: it refuses
   -- while a pickup is unresolved, so dispatch always projects from now.)
   arrive:=i.consumed_at+make_interval(secs=>((routing_private.arc(m,node,obs->'task'->>'pickup_road_node_id')->>'minutes')::numeric*60)::double precision);
   done:=greatest(greatest(arrive,(win->>'start')::timestamptz)+make_interval(secs=>((win->>'service')::numeric*60)::double precision),p_now);
  ELSE
   arrive:=at_time+make_interval(secs=>((routing_private.arc(m,node,obs->'task'->>'pickup_road_node_id')->>'minutes')::numeric*60)::double precision);
   done:=greatest(arrive,(win->>'start')::timestamptz)+make_interval(secs=>((win->>'service')::numeric*60)::double precision);
  END IF;
  lease_at:=(obs->'lease'->>'expires_at')::timestamptz;
  reason:=CASE WHEN stale THEN 'SOURCE_STALE'
   WHEN done>(win->>'end')::timestamptz THEN 'SERVICE_WINDOW'
   WHEN per_task AND done+margin>=lease_at THEN 'LEASE'
   WHEN NOT per_task AND lease_at<=done THEN 'LEASE' END;
  ok:=reason IS NULL OR reason='SOURCE_STALE';
  all_ok:=all_ok AND reason IS NULL;
  stops:=stops||jsonb_build_array(jsonb_build_object('task_id',i.task_id,'ordinal',i.ordinal,
   'task_status',obs->'task'->>'task_status','started',i.consumed_at IS NOT NULL,
   'projected_arrival',arrive,'projected_completion',done,'window_end',(win->>'end')::timestamptz,
   'lease_expires_at',lease_at,'lease_deadline',CASE WHEN per_task THEN lease_at-margin ELSE lease_at END,
   'stale',stale,'feasible',ok,'reason',reason));
  at_time:=done; node:=obs->'task'->>'pickup_road_node_id';
 END LOOP;
 finish:=at_time+make_interval(secs=>((routing_private.arc(m,node,v.depot_road_node_id)->>'minutes')::numeric*60)::double precision);
 IF NOT per_task THEN
  lease_ok:=NOT EXISTS(SELECT 1 FROM routing_private.items x JOIN public.pickup_tasks t USING(task_id) JOIN public.claim_leases le USING(claim_id)
   WHERE x.route_id=p_route AND x.released_at IS NULL AND x.collected_at IS NULL AND NOT EXISTS(SELECT 1 FROM routing_private.deferred_stops d WHERE d.route_id=x.route_id AND d.task_id=x.task_id AND d.status='DEFERRED')
   AND le.expires_at<=finish+margin);
 END IF;
 ret_ok:=finish<=origin+make_interval(secs=>(v.max_route_duration_min*60)::double precision)
  AND finish<=s.cutoff+make_interval(secs=>((pol->>'horizon_minutes')::numeric*60)::double precision) AND lease_ok;
 RETURN jsonb_build_object('route_id',p_route,'projected_at',p_now,'lease_policy',CASE WHEN per_task THEN 'PER_TASK_SERVICE_COMPLETION' ELSE 'WHOLE_HORIZON' END,
  'margin_minutes',(pol->>'dispatch_margin_minutes')::numeric,'stops',stops,'projected_return',finish,
  'return_limit',least(origin+make_interval(secs=>(v.max_route_duration_min*60)::double precision),s.cutoff+make_interval(secs=>((pol->>'horizon_minutes')::numeric*60)::double precision)),
  'return_feasible',ret_ok,'feasible',all_ok AND ret_ok);
END $$;


--
-- Name: reconciliation_participant(uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.reconciliation_participant(p_claim uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
 SELECT EXISTS(SELECT 1 FROM public.donation_claims c
 JOIN public.listings l USING(listing_id)
 JOIN public.user_profiles u ON u.user_id=auth.uid()
 LEFT JOIN public.donations d ON d.donation_id=l.donation_id
 LEFT JOIN public.hub_batches b ON b.batch_id=l.batch_id
 LEFT JOIN public.community_hubs h ON h.hub_id=b.hub_id
 WHERE c.claim_id=p_claim AND (
  (u.role='NGO' AND u.user_id=c.ngo_user_id)
  OR (l.source_type='DIRECT_DONATION' AND u.role='DONOR' AND u.user_id=d.donor_user_id)
  OR (l.source_type='HUB_BATCH' AND u.role='HUB_ADMIN' AND u.user_id=h.admin_user_id)))
$$;


--
-- Name: record_deferred_event(); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.record_deferred_event() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN
 IF TG_OP='INSERT' OR NEW.status IS DISTINCT FROM OLD.status THEN
  INSERT INTO routing_private.deferred_events(route_id,task_id,claim_id,request_id,status,actor_id)
  VALUES(NEW.route_id,NEW.task_id,NEW.claim_id,NEW.request_id,NEW.status,auth.uid());
 END IF;
 RETURN NEW;
END $$;


--
-- Name: reject_private_history_mutation(); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.reject_private_history_mutation() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN RAISE EXCEPTION 'ROUTING_HISTORY_IMMUTABLE'; END $$;


--
-- Name: release_expired_unstarted_stop(uuid, uuid, uuid, uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.release_expired_unstarted_stop(p_claim uuid, p_task uuid, p_ngo uuid, p_route uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
-- Phase 2 recovery fix. An expired claim whose stop authoritatively never started
-- is released on its own evidence. Remaining-route feasibility is NOT custody
-- evidence: it no longer turns a never-started pickup into RECONCILIATION_REQUIRED.
-- The remaining route is revalidated by check_remaining before any later dispatch.
-- Started or uncertain stops still return false (caller opens reconciliation).
DECLARE i routing_private.items%rowtype; r public.pickup_routes%rowtype; t public.pickup_tasks%rowtype; req uuid:=gen_random_uuid();
BEGIN
 SELECT * INTO i FROM routing_private.items
 WHERE route_id=p_route AND task_id=p_task AND released_at IS NULL FOR UPDATE;
 IF NOT FOUND OR i.consumed_at IS NOT NULL OR i.collected_at IS NOT NULL
  OR i.dispatch_xid IS NOT NULL OR i.complete_xid IS NOT NULL THEN RETURN false; END IF;
 SELECT * INTO t FROM public.pickup_tasks WHERE task_id=p_task;
 IF NOT FOUND OR t.task_status IS DISTINCT FROM 'PLANNED' OR t.claim_id IS DISTINCT FROM p_claim THEN RETURN false; END IF;
 SELECT * INTO r FROM public.pickup_routes WHERE route_id=p_route;
 IF NOT FOUND OR r.route_status NOT IN('AUTHORISED','IN_PROGRESS') THEN RETURN false; END IF;
 IF EXISTS(SELECT 1 FROM resolution_private.cases c
   WHERE c.route_id=p_route AND c.status IN('AWAITING_EVIDENCE','MANUAL_REVIEW')) THEN
  RETURN false; -- retain the legacy whole-route hold until authorized resolution
 END IF;
 IF EXISTS(SELECT 1 FROM routing_private.deferred_stops d
   WHERE d.route_id=p_route AND d.task_id=p_task) THEN RETURN false; END IF;
 IF EXISTS(SELECT 1 FROM public.audit_events a WHERE a.claim_id=p_claim AND a.outcome='SUCCESS'
   AND a.event_type IN('START_PICKUP','COMPLETE_PICKUP')) THEN RETURN false; END IF;
 INSERT INTO routing_private.deferred_stops(route_id,task_id,claim_id,ngo_id,request_id,reason)
 VALUES(p_route,p_task,p_claim,p_ngo,req,'LEASE_EXPIRED');
 INSERT INTO routing_private.deferred_release_permits(task_id,transaction_id)
 VALUES(p_task,pg_current_xact_id()) ON CONFLICT DO NOTHING;
 RETURN true;
END $$;


--
-- Name: restrict_to_pickup_hours(jsonb, jsonb); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.restrict_to_pickup_hours(p jsonb, w jsonb) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
 -- Narrow window w to the earliest permitted pickup interval; an empty window (end = start)
 -- when none fits, so admission and every later check refuse the task.
 SELECT CASE WHEN iv IS NULL THEN w || jsonb_build_object('end', w->'start')
             ELSE w || jsonb_build_object('start', iv->'start', 'end', iv->'end') END
 FROM (SELECT routing_private.permitted_pickup_interval(p,(w->>'start')::timestamptz,
         (w->>'end')::timestamptz,(w->>'service')::numeric) AS iv) q
$$;


--
-- Name: route_view_phase2(uuid, jsonb); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.route_view_phase2(p_route uuid, v jsonb) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE proj jsonb; per_task boolean; open boolean; stops jsonb; any_bad boolean;
BEGIN
 per_task:=routing_private.per_task_lease((SELECT sn.body->'policy' FROM routing_private.bindings b JOIN routing_private.candidates c USING(candidate_id)
   JOIN routing_private.snapshots sn USING(snapshot_id) WHERE b.route_id=p_route));
 open:=coalesce((v->>'authorization_confirmed')::boolean,false);
 IF per_task AND open THEN proj:=routing_private.project_remaining(p_route,clock_timestamp()); END IF;
 any_bad:=EXISTS(SELECT 1 FROM jsonb_array_elements(coalesce(proj->'stops','[]')) p WHERE p->>'reason' IS NOT NULL);
 SELECT coalesce(jsonb_agg(
   CASE WHEN routing_private.is_detached(p_route,(s.value->>'task_id')::uuid) THEN
     s.value||jsonb_build_object('detached',true,'detach_reason',d.reason,'detached_at',d.detached_at,
       'planned_arrival',d.original_stop->'planned_arrival',
       'can_start',false,'can_complete',false,'can_defer',false,'can_detach',false)
   ELSE
     s.value||jsonb_build_object('detached',false,
       'projected_completion',pj->'projected_completion','lease_deadline',pj->'lease_deadline','window_end',pj->'window_end',
       'projected_feasible',CASE WHEN pj IS NULL THEN NULL ELSE pj->>'reason' IS NULL END,'projection_reason',pj->'reason',
       'can_detach',per_task AND open AND pj IS NOT NULL AND NOT (pj->>'started')::boolean
         AND s.value->>'task_status'='PLANNED' AND coalesce((s.value->>'deferred_for_reconciliation')::boolean,false)=false
         AND coalesce((s.value->>'needs_reconciliation')::boolean,false)=false
         AND NOT coalesce((proj->>'feasible')::boolean,true)
         AND (pj->>'reason' IS NOT NULL OR (NOT any_bad AND NOT (proj->>'return_feasible')::boolean)))
   END ORDER BY (s.value->>'stop_order')::integer),'[]') INTO stops
 FROM jsonb_array_elements(coalesce(v->'stops','[]')) s(value)
 LEFT JOIN routing_private.detached_stops d ON d.route_id=p_route AND d.task_id=(s.value->>'task_id')::uuid
 LEFT JOIN LATERAL (SELECT p FROM jsonb_array_elements(coalesce(proj->'stops','[]')) p WHERE p->>'task_id'=s.value->>'task_id') x(pj) ON true;
 RETURN v||jsonb_build_object('stops',stops,'lease_policy',CASE WHEN per_task THEN 'PER_TASK_SERVICE_COMPLETION' ELSE 'WHOLE_HORIZON' END,
  'remaining_projection',CASE WHEN proj IS NULL THEN NULL ELSE jsonb_build_object('feasible',proj->'feasible','return_feasible',proj->'return_feasible',
   'projected_return',proj->'projected_return','return_limit',proj->'return_limit','projected_at',proj->'projected_at') END,
  'detached_count',(SELECT count(*) FROM routing_private.detached_stops WHERE route_id=p_route));
END $$;


--
-- Name: snapshot_guard(); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.snapshot_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ BEGIN
 IF TG_OP<>'UPDATE' THEN RAISE EXCEPTION 'SNAPSHOT_IMMUTABLE'; END IF;
 IF OLD.sealed_at IS NOT NULL OR NEW.matrix_id IS NULL OR NEW.sealed_at IS NULL
 OR (to_jsonb(NEW)-'matrix_id'-'sealed_at') IS DISTINCT FROM (to_jsonb(OLD)-'matrix_id'-'sealed_at')
 THEN RAISE EXCEPTION 'SNAPSHOT_IMMUTABLE'; END IF;
 RETURN NEW;
END $$;


--
-- Name: snapshot_task(jsonb, uuid); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.snapshot_task(p_body jsonb, p_task uuid) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ SELECT o FROM jsonb_array_elements(p_body->'observations') o WHERE o->'task'->>'task_id'=p_task::text $$;


--
-- Name: task_digest(jsonb); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.task_digest(p jsonb) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ SELECT routing_private.hash(((p#-'{task,task_status}')-'has_route_assignment')#-'{hub,operating_hours}') $$;


--
-- Name: task_guard(); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.task_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
DECLARE i routing_private.items%rowtype; BEGIN
 IF NEW.task_status=OLD.task_status THEN RETURN NEW; END IF;
 SELECT * INTO i FROM routing_private.items WHERE task_id=OLD.task_id AND (released_at IS NULL OR release_xid=pg_current_xact_id()) ORDER BY released_at NULLS FIRST,ordinal LIMIT 1;
 IF NEW.task_status='DISPATCHED' THEN
  IF i.dispatch_xid IS DISTINCT FROM pg_current_xact_id() OR i.consumed_at IS NULL THEN RAISE EXCEPTION 'DATABASE_DISPATCH_AUTHORIZATION_REQUIRED'; END IF;
 ELSIF NEW.task_status='COLLECTED' THEN
  IF i.complete_xid IS DISTINCT FROM pg_current_xact_id() AND NOT EXISTS(SELECT 1 FROM routing_private.legacy_inflight WHERE task_id=OLD.task_id AND complete_xid=pg_current_xact_id())
  THEN RAISE EXCEPTION 'PROTECTED_COMPLETION_REQUIRED'; END IF;
 ELSIF i.task_id IS NOT NULL THEN
  IF NOT ((OLD.task_status='CONFIRMED' AND NEW.task_status='PLANNED' AND i.planned_xid=pg_current_xact_id())
    OR (OLD.task_status='PLANNED' AND NEW.task_status='CONFIRMED' AND i.release_xid=pg_current_xact_id())
    OR (NEW.task_status='STALE' AND (EXISTS(SELECT 1 FROM resolution_private.permits p WHERE p.task_id=OLD.task_id AND p.transaction_id=pg_current_xact_id()) OR EXISTS(SELECT 1 FROM routing_private.deferred_release_permits p WHERE p.task_id=OLD.task_id AND p.transaction_id=pg_current_xact_id()))))
  THEN RAISE EXCEPTION 'RESERVED_TASK_REQUIRES_RECONCILIATION'; END IF;
 END IF;
 RETURN NEW;
END $$;


--
-- Name: task_window(jsonb, timestamp with time zone, jsonb); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.task_window(p jsonb, p_cut timestamp with time zone, p_policy jsonb) RETURNS jsonb
    LANGUAGE sql IMMUTABLE
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$
 SELECT CASE p_policy->>'pickup_time_rule'
  WHEN 'HUB_OPERATING_HOURS_DIRECT_0900_1800' THEN routing_private.restrict_to_pickup_hours(p,w)
  WHEN 'HUB_OPERATING_HOURS_DIRECT_0900_2100' THEN
   CASE WHEN iv IS NULL THEN w || jsonb_build_object('end',w->'start')
        ELSE w || iv END
  ELSE w END
 FROM (SELECT jsonb_build_object('start',greatest(p_cut,(SELECT max((d->>'availability_start')::timestamptz) FROM jsonb_array_elements(p->'donations') d)),
 'end',least(p_cut+make_interval(secs=>((p_policy->>'horizon_minutes')::numeric*60)::double precision),
 (SELECT min((d->>'availability_end')::timestamptz) FROM jsonb_array_elements(p->'donations') d),
 (p->'listing'->>'listing_expires_at')::timestamptz),
 'service',CASE WHEN p->'listing'->>'source_type'='DIRECT_DONATION' THEN (p_policy->>'direct_service_minutes')::numeric ELSE (p_policy->>'hub_service_minutes')::numeric END) AS w) base
 LEFT JOIN LATERAL (
  SELECT routing_private.permitted_pickup_interval(p,(w->>'start')::timestamptz,
   (w->>'end')::timestamptz,(w->>'service')::numeric,time '21:00') AS iv
  WHERE p_policy->>'pickup_time_rule'='HUB_OPERATING_HOURS_DIRECT_0900_2100'
 ) hours ON true
$$;


--
-- Name: worker(text); Type: FUNCTION; Schema: routing_private; Owner: -
--

CREATE FUNCTION routing_private.worker(p_role text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    SET extra_float_digits TO '0'
    AS $$ BEGIN
 IF NOT (pg_has_role(session_user,p_role,'MEMBER') AND current_setting('role') IN (p_role,'none'))
 THEN RAISE EXCEPTION 'ROUTING_WORKER_ONLY'; END IF;
END $$;


--
-- Name: active_task_route_assignments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.active_task_route_assignments (
    task_id uuid NOT NULL,
    route_id uuid NOT NULL,
    assigned_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: claim_cancellation_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.claim_cancellation_requests (
    request_id uuid NOT NULL,
    claim_id uuid NOT NULL,
    actor_user_id uuid NOT NULL,
    request_fingerprint text NOT NULL,
    response jsonb,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    completed_at timestamp with time zone,
    CONSTRAINT claim_cancellation_response_object CHECK (((response IS NULL) OR (jsonb_typeof(response) = 'object'::text)))
);


--
-- Name: claim_leases; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.claim_leases (
    lease_id uuid DEFAULT gen_random_uuid() NOT NULL,
    claim_id uuid NOT NULL,
    lease_status text DEFAULT 'ACTIVE'::text NOT NULL,
    issued_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    closed_at timestamp with time zone,
    release_reason text,
    CONSTRAINT claim_leases_check CHECK ((expires_at > issued_at)),
    CONSTRAINT claim_leases_lease_status_check CHECK ((lease_status = ANY (ARRAY['ACTIVE'::text, 'EXPIRED'::text, 'RELEASED'::text, 'COMPLETED'::text, 'RECONCILIATION_REQUIRED'::text])))
);


--
-- Name: claim_reconciliation_cases; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.claim_reconciliation_cases (
    case_id uuid DEFAULT gen_random_uuid() NOT NULL,
    claim_id uuid NOT NULL,
    listing_id uuid NOT NULL,
    donation_id uuid,
    source_type text NOT NULL,
    case_status text DEFAULT 'OPEN'::text NOT NULL,
    opened_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    resolved_at timestamp with time zone,
    resolution_reason text,
    evidence_round integer DEFAULT 1 NOT NULL,
    evidence_version bigint DEFAULT 1 NOT NULL,
    review_requested_by uuid,
    review_context text,
    CONSTRAINT claim_reconciliation_cases_case_status_check CHECK ((case_status = ANY (ARRAY['OPEN'::text, 'RESOLVED_COLLECTED'::text, 'RESOLVED_RELEASED'::text, 'MANUAL_REVIEW'::text]))),
    CONSTRAINT claim_reconciliation_cases_evidence_round_check CHECK ((evidence_round > 0)),
    CONSTRAINT claim_reconciliation_cases_evidence_version_check CHECK ((evidence_version > 0)),
    CONSTRAINT claim_reconciliation_source_type_check CHECK ((source_type = ANY (ARRAY['DIRECT_DONATION'::text, 'HUB_BATCH'::text])))
);


--
-- Name: claim_reconciliation_evidence; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.claim_reconciliation_evidence (
    request_id uuid NOT NULL,
    case_id uuid NOT NULL,
    actor_user_id uuid NOT NULL,
    handover_confirmed boolean NOT NULL,
    response jsonb,
    submitted_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    evidence_round integer DEFAULT 1 NOT NULL,
    CONSTRAINT claim_reconciliation_evidence_evidence_round_check CHECK ((evidence_round > 0)),
    CONSTRAINT claim_reconciliation_response_object CHECK (((response IS NULL) OR (jsonb_typeof(response) = 'object'::text)))
);


--
-- Name: claim_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.claim_requests (
    request_id uuid NOT NULL,
    listing_id uuid NOT NULL,
    ngo_user_id uuid NOT NULL,
    request_digest text NOT NULL,
    outcome text,
    result_claim_id uuid,
    reason_code text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    completed_at timestamp with time zone,
    CONSTRAINT claim_requests_outcome_check CHECK ((outcome = ANY (ARRAY['SUCCESS'::text, 'CONFLICT'::text, 'INELIGIBLE'::text, 'ERROR'::text])))
);


--
-- Name: community_hubs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.community_hubs (
    hub_id uuid DEFAULT gen_random_uuid() NOT NULL,
    admin_user_id uuid NOT NULL,
    hub_name text NOT NULL,
    address_text text NOT NULL,
    latitude double precision NOT NULL,
    longitude double precision NOT NULL,
    road_node_id text,
    capacity_kg numeric(12,3) NOT NULL,
    active_flag boolean DEFAULT true NOT NULL,
    operating_hours jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    has_food_safe_storage boolean DEFAULT false NOT NULL,
    has_fragile_shelving boolean DEFAULT false NOT NULL,
    has_lockable_storeroom boolean DEFAULT false NOT NULL,
    has_vehicle_access boolean DEFAULT false NOT NULL,
    CONSTRAINT community_hubs_capacity_kg_check CHECK (((capacity_kg >= (50)::numeric) AND (capacity_kg <= (250)::numeric))),
    CONSTRAINT community_hubs_latitude_check CHECK (((latitude >= ('-90'::integer)::double precision) AND (latitude <= (90)::double precision))),
    CONSTRAINT community_hubs_longitude_check CHECK (((longitude >= ('-180'::integer)::double precision) AND (longitude <= (180)::double precision)))
);


--
-- Name: COLUMN community_hubs.has_food_safe_storage; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.community_hubs.has_food_safe_storage IS 'Closed, pest-proof storage off the floor.';


--
-- Name: COLUMN community_hubs.has_fragile_shelving; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.community_hubs.has_fragile_shelving IS 'Shelves or cabinets for items that break easily.';


--
-- Name: COLUMN community_hubs.has_lockable_storeroom; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.community_hubs.has_lockable_storeroom IS 'A room or cabinet that can be locked.';


--
-- Name: COLUMN community_hubs.has_vehicle_access; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.community_hubs.has_vehicle_access IS 'Ground-floor entrance a car or van can stop next to.';


--
-- Name: coordination_config; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.coordination_config (
    singleton boolean DEFAULT true NOT NULL,
    geofence_radius_m integer DEFAULT 20000 NOT NULL,
    donation_direct_min_kg numeric(12,3) DEFAULT 10.000 NOT NULL,
    claim_lease_minutes integer DEFAULT 360 NOT NULL,
    hub_reservation_minutes integer DEFAULT 120 NOT NULL,
    batch_min_donations integer DEFAULT 3 NOT NULL,
    batch_max_donations integer DEFAULT 5 NOT NULL,
    batch_max_weight_kg numeric(12,3) DEFAULT 30 NOT NULL,
    config_version text DEFAULT 'v2.0'::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT coordination_config_batch_max_donations_check CHECK ((batch_max_donations >= 3)),
    CONSTRAINT coordination_config_batch_max_weight_kg_check CHECK ((batch_max_weight_kg > (0)::numeric)),
    CONSTRAINT coordination_config_batch_min_donations_check CHECK ((batch_min_donations > 0)),
    CONSTRAINT coordination_config_check CHECK ((batch_min_donations <= batch_max_donations)),
    CONSTRAINT coordination_config_claim_lease_minutes_check CHECK ((claim_lease_minutes = 360)),
    CONSTRAINT coordination_config_donation_direct_min_kg_check CHECK ((donation_direct_min_kg = 10.000)),
    CONSTRAINT coordination_config_geofence_radius_m_check CHECK ((geofence_radius_m = 20000)),
    CONSTRAINT coordination_config_hub_reservation_minutes_check CHECK (((hub_reservation_minutes >= 1) AND (hub_reservation_minutes <= 10080))),
    CONSTRAINT coordination_config_singleton_check CHECK (singleton)
);


--
-- Name: donation_cancellation_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.donation_cancellation_requests (
    request_id uuid NOT NULL,
    donor_user_id uuid NOT NULL,
    donation_id uuid NOT NULL,
    request_fingerprint text NOT NULL,
    response jsonb,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    completed_at timestamp with time zone,
    CONSTRAINT donation_cancellation_requests_response_check CHECK (((response IS NULL) OR (jsonb_typeof(response) = 'object'::text)))
);


--
-- Name: donation_categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.donation_categories (
    category_id uuid DEFAULT gen_random_uuid() NOT NULL,
    category_name text NOT NULL,
    active_flag boolean DEFAULT true NOT NULL,
    needs_food_safe_storage boolean DEFAULT false NOT NULL,
    needs_fragile_shelving boolean DEFAULT false NOT NULL,
    needs_lockable_storeroom boolean DEFAULT false NOT NULL,
    needs_vehicle_access boolean DEFAULT false NOT NULL
);


--
-- Name: COLUMN donation_categories.needs_food_safe_storage; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.donation_categories.needs_food_safe_storage IS 'Can attract pests or spoil (e.g. food).';


--
-- Name: COLUMN donation_categories.needs_fragile_shelving; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.donation_categories.needs_fragile_shelving IS 'Breaks when stacked (e.g. glassware, electronics).';


--
-- Name: COLUMN donation_categories.needs_lockable_storeroom; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.donation_categories.needs_lockable_storeroom IS 'Valuable (e.g. phones, laptops).';


--
-- Name: COLUMN donation_categories.needs_vehicle_access; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.donation_categories.needs_vehicle_access IS 'Bulky; a car or van must reach the door (e.g. furniture).';


--
-- Name: donation_claims; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.donation_claims (
    claim_id uuid DEFAULT gen_random_uuid() NOT NULL,
    listing_id uuid NOT NULL,
    ngo_user_id uuid NOT NULL,
    request_id uuid NOT NULL,
    claim_status text DEFAULT 'ACTIVE'::text NOT NULL,
    claimed_at timestamp with time zone DEFAULT now() NOT NULL,
    closed_at timestamp with time zone,
    close_reason text,
    CONSTRAINT donation_claims_claim_status_check CHECK ((claim_status = ANY (ARRAY['ACTIVE'::text, 'RELEASED'::text, 'EXPIRED'::text, 'COMPLETED'::text, 'CANCELLED'::text, 'RECONCILIATION_REQUIRED'::text])))
);


--
-- Name: donation_create_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.donation_create_requests (
    request_id uuid NOT NULL,
    donor_user_id uuid NOT NULL,
    request_digest text NOT NULL,
    donation_id uuid,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);


--
-- Name: donation_images; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.donation_images (
    image_id uuid DEFAULT gen_random_uuid() NOT NULL,
    donation_id uuid NOT NULL,
    owner_user_id uuid NOT NULL,
    storage_path text NOT NULL,
    content_type text NOT NULL,
    size_bytes integer NOT NULL,
    is_primary boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    display_order smallint NOT NULL,
    item_id uuid,
    CONSTRAINT donation_images_content_type_check CHECK ((content_type = ANY (ARRAY['image/jpeg'::text, 'image/png'::text, 'image/webp'::text]))),
    CONSTRAINT donation_images_order_range CHECK (((display_order >= 1) AND (display_order <= 30) AND (is_primary = (display_order = 1)))),
    CONSTRAINT donation_images_size_bytes_check CHECK (((size_bytes >= 1) AND (size_bytes <= 5242880)))
);


--
-- Name: donation_items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.donation_items (
    item_id uuid DEFAULT gen_random_uuid() NOT NULL,
    donation_id uuid NOT NULL,
    category_id uuid NOT NULL,
    item_name text NOT NULL,
    description text,
    quantity integer NOT NULL,
    unit_label text DEFAULT 'piece'::text NOT NULL,
    unit_weight_kg numeric(12,3) NOT NULL,
    item_condition text DEFAULT 'GOOD'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    item_position smallint,
    CONSTRAINT donation_items_item_condition_check CHECK ((item_condition = ANY (ARRAY['NEW'::text, 'GOOD'::text, 'FAIR'::text]))),
    CONSTRAINT donation_items_item_position_check CHECK (((item_position IS NULL) OR (item_position >= 1))),
    CONSTRAINT donation_items_quantity_check CHECK ((quantity > 0)),
    CONSTRAINT donation_items_unit_weight_kg_check CHECK ((unit_weight_kg > (0)::numeric))
);


--
-- Name: donations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.donations (
    donation_id uuid DEFAULT gen_random_uuid() NOT NULL,
    donor_user_id uuid NOT NULL,
    title text NOT NULL,
    description text,
    collection_path text,
    donation_status text DEFAULT 'SUBMITTED'::text NOT NULL,
    pickup_address text,
    latitude double precision,
    longitude double precision,
    pickup_road_node_id text,
    total_weight_kg numeric(12,3),
    availability_start timestamp with time zone,
    availability_end timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT donations_check CHECK (((availability_start IS NULL) OR (availability_end IS NULL) OR (availability_end > availability_start))),
    CONSTRAINT donations_check1 CHECK (((latitude IS NULL) = (longitude IS NULL))),
    CONSTRAINT donations_collection_path_check CHECK ((collection_path = ANY (ARRAY['DIRECT_PICKUP'::text, 'HUB_COLLECTION'::text]))),
    CONSTRAINT donations_donation_status_check CHECK ((donation_status = ANY (ARRAY['SUBMITTED'::text, 'AVAILABLE'::text, 'HUB_ASSIGNED'::text, 'AT_HUB'::text, 'BATCHED'::text, 'CLAIMED'::text, 'PICKUP_IN_PROGRESS'::text, 'COLLECTED'::text, 'CANCELLED'::text]))),
    CONSTRAINT donations_latitude_check CHECK (((latitude >= ('-90'::integer)::double precision) AND (latitude <= (90)::double precision))),
    CONSTRAINT donations_longitude_check CHECK (((longitude >= ('-180'::integer)::double precision) AND (longitude <= (180)::double precision))),
    CONSTRAINT donations_total_weight_kg_check CHECK ((total_weight_kg > (0)::numeric))
);


--
-- Name: COLUMN donations.availability_start; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.donations.availability_start IS 'Deprecated compatibility column. Donor-defined availability is not used by current creation, discovery, or claim rules.';


--
-- Name: COLUMN donations.availability_end; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.donations.availability_end IS 'Deprecated compatibility column. Donor-defined availability is not used by current creation, discovery, or claim rules.';


--
-- Name: donor_profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.donor_profiles (
    user_id uuid NOT NULL,
    role text DEFAULT 'DONOR'::text NOT NULL,
    CONSTRAINT donor_profiles_role_check CHECK ((role = 'DONOR'::text))
);


--
-- Name: hub_accepted_categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hub_accepted_categories (
    hub_id uuid NOT NULL,
    category_id uuid NOT NULL
);


--
-- Name: hub_admin_profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hub_admin_profiles (
    user_id uuid NOT NULL,
    role text DEFAULT 'HUB_ADMIN'::text NOT NULL,
    hub_address text,
    latitude double precision,
    longitude double precision,
    verified_at timestamp with time zone,
    CONSTRAINT hub_admin_profiles_role_check CHECK ((role = 'HUB_ADMIN'::text))
);


--
-- Name: hub_batch_images; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hub_batch_images (
    image_id uuid DEFAULT gen_random_uuid() NOT NULL,
    batch_id uuid NOT NULL,
    owner_user_id uuid NOT NULL,
    storage_path text NOT NULL,
    content_type text NOT NULL,
    size_bytes integer NOT NULL,
    is_primary boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT hub_batch_images_content_type_check CHECK ((content_type = ANY (ARRAY['image/jpeg'::text, 'image/png'::text, 'image/webp'::text]))),
    CONSTRAINT hub_batch_images_size_bytes_check CHECK (((size_bytes >= 1) AND (size_bytes <= 5242880)))
);


--
-- Name: hub_batch_members; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hub_batch_members (
    batch_id uuid NOT NULL,
    hub_id uuid NOT NULL,
    donation_id uuid NOT NULL,
    membership_status text DEFAULT 'ACTIVE'::text NOT NULL,
    added_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT hub_batch_members_membership_status_check CHECK ((membership_status = ANY (ARRAY['ACTIVE'::text, 'RELEASED'::text])))
);


--
-- Name: hub_batches; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hub_batches (
    batch_id uuid DEFAULT gen_random_uuid() NOT NULL,
    hub_id uuid NOT NULL,
    batch_category_id uuid,
    batch_status text DEFAULT 'DRAFT'::text NOT NULL,
    batch_weight_kg numeric(12,3) DEFAULT 0 NOT NULL,
    batch_donation_count integer DEFAULT 0 NOT NULL,
    batch_version bigint DEFAULT 1 NOT NULL,
    created_by uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    published_at timestamp with time zone,
    CONSTRAINT hub_batches_batch_donation_count_check CHECK ((batch_donation_count >= 0)),
    CONSTRAINT hub_batches_batch_status_check CHECK ((batch_status = ANY (ARRAY['DRAFT'::text, 'PUBLISHED'::text, 'CLAIMED'::text, 'COLLECTED'::text, 'CANCELLED'::text]))),
    CONSTRAINT hub_batches_batch_version_check CHECK ((batch_version > 0)),
    CONSTRAINT hub_batches_batch_weight_kg_check CHECK ((batch_weight_kg >= (0)::numeric))
);


--
-- Name: hub_inventory; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hub_inventory (
    donation_id uuid NOT NULL,
    hub_id uuid NOT NULL,
    inventory_status text DEFAULT 'STORED'::text NOT NULL,
    recorded_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT hub_inventory_inventory_status_check CHECK ((inventory_status = ANY (ARRAY['STORED'::text, 'BATCHED'::text, 'COLLECTED'::text, 'RECONCILIATION_REQUIRED'::text])))
);


--
-- Name: hub_receipts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hub_receipts (
    receipt_id uuid DEFAULT gen_random_uuid() NOT NULL,
    reservation_id uuid NOT NULL,
    donation_id uuid NOT NULL,
    hub_id uuid NOT NULL,
    received_by uuid NOT NULL,
    receipt_status text DEFAULT 'CONFIRMED'::text NOT NULL,
    received_weight_kg numeric(12,3) NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT hub_receipts_receipt_status_check CHECK ((receipt_status = ANY (ARRAY['CONFIRMED'::text, 'RECONCILIATION_REQUIRED'::text]))),
    CONSTRAINT hub_receipts_received_weight_kg_check CHECK ((received_weight_kg > (0)::numeric))
);


--
-- Name: hub_reservations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.hub_reservations (
    reservation_id uuid DEFAULT gen_random_uuid() NOT NULL,
    donation_id uuid NOT NULL,
    hub_id uuid NOT NULL,
    reserved_weight_kg numeric(12,3) NOT NULL,
    reservation_status text DEFAULT 'ACTIVE'::text NOT NULL,
    reserved_at timestamp with time zone DEFAULT now() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    CONSTRAINT hub_reservations_check CHECK ((expires_at > reserved_at)),
    CONSTRAINT hub_reservations_reservation_status_check CHECK ((reservation_status = ANY (ARRAY['ACTIVE'::text, 'CONSUMED'::text, 'RELEASED'::text, 'EXPIRED'::text]))),
    CONSTRAINT hub_reservations_reserved_weight_kg_check CHECK ((reserved_weight_kg > (0)::numeric))
);


--
-- Name: listing_eligibility_refresh_jobs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.listing_eligibility_refresh_jobs (
    job_id bigint NOT NULL,
    listing_id uuid NOT NULL,
    eligibility_generation bigint NOT NULL,
    expected_road_node_id text NOT NULL,
    expected_snapshot_id text NOT NULL,
    job_status text DEFAULT 'PENDING'::text NOT NULL,
    attempt_count integer DEFAULT 0 NOT NULL,
    requested_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    started_at timestamp with time zone,
    completed_at timestamp with time zone,
    last_error_code text,
    CONSTRAINT listing_eligibility_refresh_jobs_attempt_count_check CHECK ((attempt_count >= 0)),
    CONSTRAINT listing_eligibility_refresh_jobs_job_status_check CHECK ((job_status = ANY (ARRAY['PENDING'::text, 'PROCESSING'::text, 'COMPLETED'::text, 'FAILED'::text, 'SUPERSEDED'::text])))
);


--
-- Name: listing_eligibility_refresh_jobs_job_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.listing_eligibility_refresh_jobs ALTER COLUMN job_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.listing_eligibility_refresh_jobs_job_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: listings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.listings (
    listing_id uuid DEFAULT gen_random_uuid() NOT NULL,
    source_type text NOT NULL,
    donation_id uuid,
    batch_id uuid,
    listing_status text DEFAULT 'AVAILABLE'::text NOT NULL,
    listing_weight_kg numeric(12,3) NOT NULL,
    pickup_latitude double precision NOT NULL,
    pickup_longitude double precision NOT NULL,
    pickup_road_node_id text,
    listing_version bigint DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    listing_expires_at timestamp with time zone,
    eligibility_generation bigint DEFAULT 0 NOT NULL,
    CONSTRAINT listings_check CHECK ((((source_type = 'DIRECT_DONATION'::text) AND (donation_id IS NOT NULL) AND (batch_id IS NULL)) OR ((source_type = 'HUB_BATCH'::text) AND (batch_id IS NOT NULL) AND (donation_id IS NULL)))),
    CONSTRAINT listings_listing_status_check CHECK ((listing_status = ANY (ARRAY['AVAILABLE'::text, 'CLAIMED'::text, 'CLOSED'::text, 'CANCELLED'::text]))),
    CONSTRAINT listings_listing_version_check CHECK ((listing_version > 0)),
    CONSTRAINT listings_listing_weight_kg_check CHECK ((listing_weight_kg > (0)::numeric)),
    CONSTRAINT listings_pickup_latitude_check CHECK (((pickup_latitude >= ('-90'::integer)::double precision) AND (pickup_latitude <= (90)::double precision))),
    CONSTRAINT listings_pickup_longitude_check CHECK (((pickup_longitude >= ('-180'::integer)::double precision) AND (pickup_longitude <= (180)::double precision))),
    CONSTRAINT listings_source_type_check CHECK ((source_type = ANY (ARRAY['DIRECT_DONATION'::text, 'HUB_BATCH'::text])))
);


--
-- Name: ngo_eligibility_refresh_jobs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ngo_eligibility_refresh_jobs (
    job_id bigint NOT NULL,
    ngo_user_id uuid NOT NULL,
    location_generation bigint NOT NULL,
    expected_road_node_id text NOT NULL,
    expected_snapshot_id text NOT NULL,
    job_status text DEFAULT 'PENDING'::text NOT NULL,
    attempt_count integer DEFAULT 0 NOT NULL,
    requested_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    started_at timestamp with time zone,
    completed_at timestamp with time zone,
    last_error_code text,
    CONSTRAINT ngo_eligibility_refresh_jobs_attempt_count_check CHECK ((attempt_count >= 0)),
    CONSTRAINT ngo_eligibility_refresh_jobs_job_status_check CHECK ((job_status = ANY (ARRAY['PENDING'::text, 'PROCESSING'::text, 'COMPLETED'::text, 'FAILED'::text, 'SUPERSEDED'::text])))
);


--
-- Name: ngo_eligibility_refresh_jobs_job_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.ngo_eligibility_refresh_jobs ALTER COLUMN job_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.ngo_eligibility_refresh_jobs_job_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: ngo_listing_road_eligibility; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ngo_listing_road_eligibility (
    listing_id uuid NOT NULL,
    ngo_user_id uuid NOT NULL,
    network_snapshot_id text NOT NULL,
    ngo_road_node_id text NOT NULL,
    listing_road_node_id text NOT NULL,
    road_distance_km double precision,
    geofence_radius_m integer NOT NULL,
    outcome text NOT NULL,
    computed_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT ngo_listing_road_eligibility_consistent CHECK ((((outcome = 'ELIGIBLE'::text) AND (road_distance_km IS NOT NULL) AND ((road_distance_km * (1000)::double precision) <= (geofence_radius_m)::double precision)) OR ((outcome = 'OUTSIDE_GEOFENCE'::text) AND ((road_distance_km IS NULL) OR ((road_distance_km * (1000)::double precision) > (geofence_radius_m)::double precision))) OR ((outcome = 'ROUTE_UNAVAILABLE'::text) AND (road_distance_km IS NULL)))),
    CONSTRAINT ngo_listing_road_eligibility_outcome_check CHECK ((outcome = ANY (ARRAY['ELIGIBLE'::text, 'OUTSIDE_GEOFENCE'::text, 'ROUTE_UNAVAILABLE'::text])))
);


--
-- Name: ngo_profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ngo_profiles (
    user_id uuid NOT NULL,
    role text DEFAULT 'NGO'::text NOT NULL,
    ngo_name text NOT NULL,
    operating_address text,
    latitude double precision,
    longitude double precision,
    road_node_id text,
    active_flag boolean DEFAULT true NOT NULL,
    location_verified_at timestamp with time zone,
    location_generation bigint DEFAULT 0 NOT NULL,
    CONSTRAINT ngo_profiles_latitude_check CHECK (((latitude >= ('-90'::integer)::double precision) AND (latitude <= (90)::double precision))),
    CONSTRAINT ngo_profiles_longitude_check CHECK (((longitude >= ('-180'::integer)::double precision) AND (longitude <= (180)::double precision))),
    CONSTRAINT ngo_profiles_operating_address_check CHECK ((btrim(operating_address) <> ''::text)),
    CONSTRAINT ngo_profiles_role_check CHECK ((role = 'NGO'::text))
);


--
-- Name: operation_failure_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.operation_failure_events (
    failure_id uuid DEFAULT gen_random_uuid() NOT NULL,
    request_id uuid,
    actor_user_id uuid,
    actor_role text,
    operation_name text NOT NULL,
    donation_id uuid,
    listing_id uuid,
    claim_id uuid,
    reason_code text NOT NULL,
    occurred_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    details jsonb DEFAULT '{}'::jsonb NOT NULL
);


--
-- Name: pickup_route_stops; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pickup_route_stops (
    route_id uuid NOT NULL,
    ngo_user_id uuid NOT NULL,
    stop_order integer NOT NULL,
    task_id uuid NOT NULL,
    planned_arrival timestamp with time zone,
    CONSTRAINT pickup_route_stops_stop_order_check CHECK ((stop_order > 0))
);


--
-- Name: pickup_routes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pickup_routes (
    route_id uuid DEFAULT gen_random_uuid() NOT NULL,
    ngo_user_id uuid NOT NULL,
    vehicle_id uuid NOT NULL,
    route_status text DEFAULT 'DRAFT'::text NOT NULL,
    matrix_id text,
    total_distance_km numeric(14,3),
    total_duration_min numeric(14,3),
    planned_at timestamp with time zone DEFAULT now() NOT NULL,
    authorised_at timestamp with time zone,
    validation_reference text,
    CONSTRAINT pickup_routes_route_status_check CHECK ((route_status = ANY (ARRAY['DRAFT'::text, 'VALIDATED'::text, 'AUTHORISED'::text, 'IN_PROGRESS'::text, 'COMPLETED'::text, 'CANCELLED'::text, 'STALE'::text, 'ABANDONED'::text]))),
    CONSTRAINT pickup_routes_total_distance_km_check CHECK ((total_distance_km >= (0)::numeric)),
    CONSTRAINT pickup_routes_total_duration_min_check CHECK ((total_duration_min >= (0)::numeric))
);


--
-- Name: pickup_tasks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pickup_tasks (
    task_id uuid DEFAULT gen_random_uuid() NOT NULL,
    claim_id uuid NOT NULL,
    listing_id uuid NOT NULL,
    ngo_user_id uuid NOT NULL,
    pickup_road_node_id text NOT NULL,
    load_kg numeric(12,3) NOT NULL,
    task_status text DEFAULT 'CONFIRMED'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT pickup_tasks_load_kg_check CHECK ((load_kg > (0)::numeric)),
    CONSTRAINT pickup_tasks_task_status_check CHECK ((task_status = ANY (ARRAY['CONFIRMED'::text, 'PLANNED'::text, 'DISPATCHED'::text, 'COLLECTED'::text, 'CANCELLED'::text, 'STALE'::text])))
);


--
-- Name: road_network_coverage; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.road_network_coverage (
    network_snapshot_id text NOT NULL,
    coverage_area extensions.geometry(MultiPolygon,4326) NOT NULL,
    max_snap_distance_m integer DEFAULT 500 NOT NULL,
    provenance text NOT NULL,
    dataset_kind text DEFAULT 'OPERATIONAL'::text NOT NULL,
    node_count integer,
    edge_count integer,
    approved_at timestamp with time zone,
    active_flag boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT road_network_active_requires_approval CHECK (((NOT active_flag) OR (approved_at IS NOT NULL))),
    CONSTRAINT road_network_coverage_dataset_kind_check CHECK ((dataset_kind = ANY (ARRAY['OPERATIONAL'::text, 'BENCHMARK'::text]))),
    CONSTRAINT road_network_coverage_edge_count_check CHECK (((edge_count IS NULL) OR (edge_count > 0))),
    CONSTRAINT road_network_coverage_max_snap_distance_m_check CHECK ((max_snap_distance_m = 500)),
    CONSTRAINT road_network_coverage_node_count_check CHECK (((node_count IS NULL) OR (node_count > 0))),
    CONSTRAINT road_network_operational_not_benchmark CHECK (((dataset_kind <> 'OPERATIONAL'::text) OR ((network_snapshot_id ~~ 'OSM-OPS-%'::text) AND (provenance ~~ 'OPERATIONAL;%'::text))))
);


--
-- Name: road_network_edges; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.road_network_edges (
    edge_id integer NOT NULL,
    source_node bigint NOT NULL,
    target_node bigint NOT NULL,
    road_km real NOT NULL,
    travel_minutes real NOT NULL,
    CONSTRAINT road_network_edges_road_km_check CHECK ((road_km > (0)::double precision)),
    CONSTRAINT road_network_edges_travel_minutes_check CHECK ((travel_minutes > (0)::double precision))
);


--
-- Name: road_network_edges_edge_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.road_network_edges ALTER COLUMN edge_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.road_network_edges_edge_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: road_network_nodes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.road_network_nodes (
    osm_node_id bigint NOT NULL,
    network_snapshot_id text NOT NULL,
    latitude double precision NOT NULL,
    longitude double precision NOT NULL,
    geog extensions.geography(Point,4326) GENERATED ALWAYS AS ((extensions.st_setsrid(extensions.st_makepoint(longitude, latitude), 4326))::extensions.geography) STORED,
    component_id integer NOT NULL,
    active_flag boolean DEFAULT true NOT NULL,
    CONSTRAINT road_network_nodes_latitude_check CHECK (((latitude >= ('-90'::integer)::double precision) AND (latitude <= (90)::double precision))),
    CONSTRAINT road_network_nodes_longitude_check CHECK (((longitude >= ('-180'::integer)::double precision) AND (longitude <= (180)::double precision))),
    CONSTRAINT road_network_nodes_osm_node_id_check CHECK ((osm_node_id > 0))
);


--
-- Name: user_profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.user_profiles (
    user_id uuid NOT NULL,
    full_name text NOT NULL,
    phone_number text,
    role text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT user_profiles_role_check CHECK ((role = ANY (ARRAY['DONOR'::text, 'NGO'::text, 'HUB_ADMIN'::text])))
);


--
-- Name: vehicles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.vehicles (
    vehicle_id uuid DEFAULT gen_random_uuid() NOT NULL,
    ngo_user_id uuid NOT NULL,
    vehicle_label text NOT NULL,
    payload_capacity_kg numeric(12,3) NOT NULL,
    depot_road_node_id text,
    active_flag boolean DEFAULT true NOT NULL,
    vehicle_type text,
    fixed_cost_rm numeric,
    distance_cost_rm_per_km numeric,
    max_route_duration_min numeric,
    available_for_planning boolean DEFAULT false NOT NULL,
    vehicle_version bigint DEFAULT 1 NOT NULL,
    updated_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    registration_request_id uuid,
    registration_payload jsonb,
    CONSTRAINT vehicles_c1_available_complete CHECK (((NOT available_for_planning) OR (active_flag AND (vehicle_type IS NOT NULL) AND (fixed_cost_rm IS NOT NULL) AND (distance_cost_rm_per_km IS NOT NULL) AND (max_route_duration_min IS NOT NULL) AND (depot_road_node_id IS NOT NULL)))),
    CONSTRAINT vehicles_c1_fields CHECK ((((vehicle_type IS NULL) OR ((length(btrim(vehicle_type)) >= 1) AND (length(btrim(vehicle_type)) <= 80))) AND (payload_capacity_kg <> ALL (ARRAY['NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric])) AND ((fixed_cost_rm IS NULL) OR ((fixed_cost_rm >= (0)::numeric) AND (fixed_cost_rm < 'Infinity'::numeric) AND (scale(fixed_cost_rm) <= 2))) AND ((distance_cost_rm_per_km IS NULL) OR ((distance_cost_rm_per_km >= (0)::numeric) AND (distance_cost_rm_per_km < 'Infinity'::numeric) AND (scale(distance_cost_rm_per_km) <= 4))) AND ((max_route_duration_min IS NULL) OR ((max_route_duration_min > (0)::numeric) AND (max_route_duration_min < 'Infinity'::numeric) AND (scale(max_route_duration_min) <= 3))) AND (vehicle_version > 0))),
    CONSTRAINT vehicles_payload_capacity_kg_check CHECK ((payload_capacity_kg > (0)::numeric))
);


--
-- Name: config; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.config (
    singleton boolean DEFAULT true NOT NULL,
    enabled boolean DEFAULT false NOT NULL,
    CONSTRAINT config_singleton_check CHECK (singleton)
);


--
-- Name: evidence; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.evidence (
    evidence_id uuid DEFAULT gen_random_uuid() NOT NULL,
    case_id uuid NOT NULL,
    task_id uuid,
    actor_id uuid NOT NULL,
    assertion text NOT NULL,
    version bigint NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT evidence_assertion_check CHECK ((assertion = ANY (ARRAY['NO_HANDOVER_SOURCE_RETAINS_GOODS'::text, 'HANDOVER_TO_NGO_CONFIRMED'::text, 'UNKNOWN_CUSTODY'::text, 'VEHICLE_RETURNED_TO_NGO_CONTROL'::text])))
);


--
-- Name: finalizations; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.finalizations (
    route_id uuid NOT NULL,
    case_id uuid NOT NULL,
    transaction_id xid8 NOT NULL
);


--
-- Name: incidents; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.incidents (
    incident_id uuid DEFAULT gen_random_uuid() NOT NULL,
    case_id uuid NOT NULL,
    task_id uuid,
    actor_id uuid NOT NULL,
    assertion text NOT NULL,
    case_version bigint NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT incidents_assertion_check CHECK ((assertion = ANY (ARRAY['NO_HANDOVER_SOURCE_RETAINS_GOODS'::text, 'HANDOVER_TO_NGO_CONFIRMED'::text, 'UNKNOWN_CUSTODY'::text])))
);


--
-- Name: items; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.items (
    case_id uuid NOT NULL,
    task_id uuid NOT NULL,
    claim_id uuid NOT NULL,
    source_actor uuid NOT NULL,
    source_role text NOT NULL,
    initial_class text NOT NULL,
    observation_digest text NOT NULL,
    CONSTRAINT items_source_role_check CHECK ((source_role = ANY (ARRAY['DONOR'::text, 'HUB_ADMIN'::text])))
);


--
-- Name: operators; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.operators (
    login_name name NOT NULL,
    operator_label text NOT NULL,
    active boolean DEFAULT true NOT NULL,
    CONSTRAINT operators_operator_label_check CHECK (((length(operator_label) >= 1) AND (length(operator_label) <= 120)))
);


--
-- Name: permits; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.permits (
    task_id uuid NOT NULL,
    case_id uuid NOT NULL,
    transaction_id xid8 NOT NULL
);


--
-- Name: releases; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.releases (
    case_id uuid NOT NULL,
    task_id uuid NOT NULL,
    original_assignment jsonb NOT NULL,
    disposition text NOT NULL,
    released_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);


--
-- Name: requests; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.requests (
    actor_key text NOT NULL,
    request_id uuid NOT NULL,
    operation text NOT NULL,
    payload_digest text NOT NULL,
    result jsonb NOT NULL
);


--
-- Name: test_runs; Type: TABLE; Schema: resolution_private; Owner: -
--

CREATE TABLE resolution_private.test_runs (
    run_id uuid NOT NULL,
    project_ref text NOT NULL,
    manifest_digest text NOT NULL,
    ngo_id uuid NOT NULL,
    vehicle_id uuid NOT NULL,
    fixture_claim_ids uuid[] NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT test_runs_fixture_claim_ids_check CHECK ((cardinality(fixture_claim_ids) > 0)),
    CONSTRAINT test_runs_manifest_digest_check CHECK ((manifest_digest ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT test_runs_project_ref_check CHECK ((project_ref = 'rcgyuwiidqvrgbxswhqj'::text))
);


--
-- Name: cancelled_stop_history; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.cancelled_stop_history (
    route_id uuid NOT NULL,
    task_id uuid NOT NULL,
    ngo_id uuid NOT NULL,
    stop_order integer NOT NULL,
    original_stop jsonb NOT NULL,
    archived_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);


--
-- Name: candidates; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.candidates (
    candidate_id uuid DEFAULT gen_random_uuid() NOT NULL,
    request_id uuid NOT NULL,
    snapshot_id uuid NOT NULL,
    body jsonb NOT NULL,
    digest text NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);


--
-- Name: coord_current_evidence; Type: VIEW; Schema: routing_private; Owner: -
--

CREATE VIEW routing_private.coord_current_evidence AS
 SELECT e.request_id,
    e.case_id,
    e.actor_user_id,
    e.handover_confirmed,
    e.response,
    e.submitted_at,
    e.evidence_round
   FROM (public.claim_reconciliation_evidence e
     JOIN public.claim_reconciliation_cases rc USING (case_id))
  WHERE (e.evidence_round = rc.evidence_round);


--
-- Name: deferred_events; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.deferred_events (
    event_id uuid DEFAULT gen_random_uuid() NOT NULL,
    route_id uuid NOT NULL,
    task_id uuid NOT NULL,
    claim_id uuid NOT NULL,
    request_id uuid NOT NULL,
    status text NOT NULL,
    actor_id uuid,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT deferred_events_status_check CHECK ((status = ANY (ARRAY['DEFERRED'::text, 'RESOLVED_COLLECTED'::text, 'RESOLVED_UNCOLLECTED'::text])))
);


--
-- Name: deferred_release_permits; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.deferred_release_permits (
    task_id uuid NOT NULL,
    transaction_id xid8 NOT NULL
);


--
-- Name: deferred_requests; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.deferred_requests (
    ngo_id uuid NOT NULL,
    request_id uuid NOT NULL,
    route_id uuid NOT NULL,
    task_id uuid NOT NULL,
    payload_digest text NOT NULL,
    result jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);


--
-- Name: deferred_stops; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.deferred_stops (
    route_id uuid NOT NULL,
    task_id uuid NOT NULL,
    claim_id uuid NOT NULL,
    ngo_id uuid NOT NULL,
    request_id uuid NOT NULL,
    status text DEFAULT 'DEFERRED'::text NOT NULL,
    reason text NOT NULL,
    deferred_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    resolved_at timestamp with time zone,
    CONSTRAINT deferred_stops_check CHECK (((status = 'DEFERRED'::text) = (resolved_at IS NULL))),
    CONSTRAINT deferred_stops_reason_check CHECK ((reason = ANY (ARRAY['LEASE_EXPIRED'::text, 'RECONCILIATION_REQUIRED'::text]))),
    CONSTRAINT deferred_stops_status_check CHECK ((status = ANY (ARRAY['DEFERRED'::text, 'RESOLVED_COLLECTED'::text, 'RESOLVED_UNCOLLECTED'::text])))
);


--
-- Name: detached_stops; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.detached_stops (
    route_id uuid NOT NULL,
    task_id uuid NOT NULL,
    claim_id uuid NOT NULL,
    ngo_id uuid NOT NULL,
    request_id uuid NOT NULL,
    reason text NOT NULL,
    projection jsonb NOT NULL,
    original_stop jsonb NOT NULL,
    detached_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT detached_stops_reason_check CHECK ((reason = ANY (ARRAY['LEASE'::text, 'SERVICE_WINDOW'::text, 'SOURCE_STALE'::text, 'ROUTE_RETURN'::text])))
);


--
-- Name: graphs; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.graphs (
    graph_id uuid DEFAULT gen_random_uuid() NOT NULL,
    request_id uuid NOT NULL,
    coverage_snapshot text NOT NULL,
    content_digest text NOT NULL,
    speed_profile text NOT NULL,
    node_count bigint NOT NULL,
    edge_count bigint NOT NULL,
    precision_policy text NOT NULL,
    float_output_profile text DEFAULT 'PG_REAL_OUTPUT_0'::text NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT graphs_float_output_profile_check CHECK ((float_output_profile = 'PG_REAL_OUTPUT_0'::text))
);


--
-- Name: items; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.items (
    route_id uuid NOT NULL,
    task_id uuid NOT NULL,
    ordinal integer NOT NULL,
    observation_digest text NOT NULL,
    planned_xid xid8 NOT NULL,
    dispatch_xid xid8,
    complete_xid xid8,
    release_xid xid8,
    consumed_at timestamp with time zone,
    collected_at timestamp with time zone,
    released_at timestamp with time zone,
    CONSTRAINT items_ordinal_check CHECK ((ordinal > 0))
);


--
-- Name: legacy_inflight; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.legacy_inflight (
    task_id uuid NOT NULL,
    complete_xid xid8
);


--
-- Name: matrices; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.matrices (
    matrix_id uuid DEFAULT gen_random_uuid() NOT NULL,
    request_id uuid NOT NULL,
    graph_id uuid NOT NULL,
    body jsonb NOT NULL,
    digest text NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);


--
-- Name: mixed_route_closures; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.mixed_route_closures (
    route_id uuid NOT NULL,
    ngo_id uuid NOT NULL,
    request_id uuid NOT NULL,
    payload_digest text NOT NULL,
    transaction_id xid8 NOT NULL,
    result jsonb NOT NULL,
    accountability_confirmed boolean NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    CONSTRAINT mixed_route_closures_accountability_confirmed_check CHECK (accountability_confirmed)
);


--
-- Name: policies; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.policies (
    policy_id uuid DEFAULT gen_random_uuid() NOT NULL,
    request_id uuid NOT NULL,
    body jsonb NOT NULL,
    digest text NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);


--
-- Name: requests; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.requests (
    ngo_id uuid NOT NULL,
    request_id uuid NOT NULL,
    operation text NOT NULL,
    payload_digest text NOT NULL,
    result jsonb NOT NULL
);


--
-- Name: snapshots; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.snapshots (
    snapshot_id uuid DEFAULT gen_random_uuid() NOT NULL,
    ngo_id uuid NOT NULL,
    request_id uuid NOT NULL,
    policy_id uuid NOT NULL,
    cutoff timestamp with time zone NOT NULL,
    body jsonb NOT NULL,
    digest text NOT NULL,
    matrix_id uuid,
    sealed_at timestamp with time zone,
    CONSTRAINT snapshots_check CHECK (((matrix_id IS NULL) = (sealed_at IS NULL)))
);


--
-- Name: validations; Type: TABLE; Schema: routing_private; Owner: -
--

CREATE TABLE routing_private.validations (
    candidate_id uuid NOT NULL,
    candidate_digest text NOT NULL,
    report jsonb NOT NULL,
    validator_role text NOT NULL,
    created_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);


--
-- Name: active_task_route_assignments active_task_route_assignments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_task_route_assignments
    ADD CONSTRAINT active_task_route_assignments_pkey PRIMARY KEY (task_id);


--
-- Name: active_task_route_assignments active_task_route_assignments_task_id_route_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_task_route_assignments
    ADD CONSTRAINT active_task_route_assignments_task_id_route_id_key UNIQUE (task_id, route_id);


--
-- Name: audit_events audit_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_events
    ADD CONSTRAINT audit_events_pkey PRIMARY KEY (event_id);


--
-- Name: claim_cancellation_requests claim_cancellation_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_cancellation_requests
    ADD CONSTRAINT claim_cancellation_requests_pkey PRIMARY KEY (request_id);


--
-- Name: claim_leases claim_leases_claim_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_leases
    ADD CONSTRAINT claim_leases_claim_id_key UNIQUE (claim_id);


--
-- Name: claim_leases claim_leases_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_leases
    ADD CONSTRAINT claim_leases_pkey PRIMARY KEY (lease_id);


--
-- Name: claim_reconciliation_cases claim_reconciliation_case_claim_unique; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_reconciliation_cases
    ADD CONSTRAINT claim_reconciliation_case_claim_unique UNIQUE (claim_id);


--
-- Name: claim_reconciliation_cases claim_reconciliation_cases_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_reconciliation_cases
    ADD CONSTRAINT claim_reconciliation_cases_pkey PRIMARY KEY (case_id);


--
-- Name: claim_reconciliation_evidence claim_reconciliation_evidence_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_reconciliation_evidence
    ADD CONSTRAINT claim_reconciliation_evidence_pkey PRIMARY KEY (request_id);


--
-- Name: claim_reconciliation_evidence claim_reconciliation_one_response_per_round; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_reconciliation_evidence
    ADD CONSTRAINT claim_reconciliation_one_response_per_round UNIQUE (case_id, actor_user_id, evidence_round);


--
-- Name: claim_requests claim_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_requests
    ADD CONSTRAINT claim_requests_pkey PRIMARY KEY (request_id);


--
-- Name: community_hubs community_hubs_hub_id_admin_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.community_hubs
    ADD CONSTRAINT community_hubs_hub_id_admin_user_id_key UNIQUE (hub_id, admin_user_id);


--
-- Name: community_hubs community_hubs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.community_hubs
    ADD CONSTRAINT community_hubs_pkey PRIMARY KEY (hub_id);


--
-- Name: coordination_config coordination_config_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.coordination_config
    ADD CONSTRAINT coordination_config_pkey PRIMARY KEY (singleton);


--
-- Name: donation_cancellation_requests donation_cancellation_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_cancellation_requests
    ADD CONSTRAINT donation_cancellation_requests_pkey PRIMARY KEY (request_id);


--
-- Name: donation_categories donation_categories_category_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_categories
    ADD CONSTRAINT donation_categories_category_name_key UNIQUE (category_name);


--
-- Name: donation_categories donation_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_categories
    ADD CONSTRAINT donation_categories_pkey PRIMARY KEY (category_id);


--
-- Name: donation_claims donation_claims_claim_id_listing_id_ngo_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_claims
    ADD CONSTRAINT donation_claims_claim_id_listing_id_ngo_user_id_key UNIQUE (claim_id, listing_id, ngo_user_id);


--
-- Name: donation_claims donation_claims_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_claims
    ADD CONSTRAINT donation_claims_pkey PRIMARY KEY (claim_id);


--
-- Name: donation_claims donation_claims_request_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_claims
    ADD CONSTRAINT donation_claims_request_id_key UNIQUE (request_id);


--
-- Name: donation_create_requests donation_create_requests_donation_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_create_requests
    ADD CONSTRAINT donation_create_requests_donation_id_key UNIQUE (donation_id);


--
-- Name: donation_create_requests donation_create_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_create_requests
    ADD CONSTRAINT donation_create_requests_pkey PRIMARY KEY (request_id);


--
-- Name: donation_images donation_images_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_images
    ADD CONSTRAINT donation_images_pkey PRIMARY KEY (image_id);


--
-- Name: donation_images donation_images_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_images
    ADD CONSTRAINT donation_images_storage_path_key UNIQUE (storage_path);


--
-- Name: donation_items donation_items_item_id_donation_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_items
    ADD CONSTRAINT donation_items_item_id_donation_id_key UNIQUE (item_id, donation_id);


--
-- Name: donation_items donation_items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_items
    ADD CONSTRAINT donation_items_pkey PRIMARY KEY (item_id);


--
-- Name: donations donations_description_length; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.donations
    ADD CONSTRAINT donations_description_length CHECK (((description IS NULL) OR (char_length(description) <= 1000))) NOT VALID;


--
-- Name: donations donations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donations
    ADD CONSTRAINT donations_pkey PRIMARY KEY (donation_id);


--
-- Name: donations donations_title_length; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.donations
    ADD CONSTRAINT donations_title_length CHECK (((char_length(btrim(title)) >= 1) AND (char_length(btrim(title)) <= 80))) NOT VALID;


--
-- Name: donor_profiles donor_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donor_profiles
    ADD CONSTRAINT donor_profiles_pkey PRIMARY KEY (user_id);


--
-- Name: hub_accepted_categories hub_accepted_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_accepted_categories
    ADD CONSTRAINT hub_accepted_categories_pkey PRIMARY KEY (hub_id, category_id);


--
-- Name: hub_admin_profiles hub_admin_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_admin_profiles
    ADD CONSTRAINT hub_admin_profiles_pkey PRIMARY KEY (user_id);


--
-- Name: hub_batch_images hub_batch_images_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batch_images
    ADD CONSTRAINT hub_batch_images_pkey PRIMARY KEY (image_id);


--
-- Name: hub_batch_images hub_batch_images_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batch_images
    ADD CONSTRAINT hub_batch_images_storage_path_key UNIQUE (storage_path);


--
-- Name: hub_batch_members hub_batch_members_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batch_members
    ADD CONSTRAINT hub_batch_members_pkey PRIMARY KEY (batch_id, donation_id);


--
-- Name: hub_batches hub_batches_batch_id_hub_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batches
    ADD CONSTRAINT hub_batches_batch_id_hub_id_key UNIQUE (batch_id, hub_id);


--
-- Name: hub_batches hub_batches_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batches
    ADD CONSTRAINT hub_batches_pkey PRIMARY KEY (batch_id);


--
-- Name: hub_inventory hub_inventory_donation_id_hub_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_inventory
    ADD CONSTRAINT hub_inventory_donation_id_hub_id_key UNIQUE (donation_id, hub_id);


--
-- Name: hub_inventory hub_inventory_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_inventory
    ADD CONSTRAINT hub_inventory_pkey PRIMARY KEY (donation_id);


--
-- Name: hub_receipts hub_receipts_donation_id_hub_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_receipts
    ADD CONSTRAINT hub_receipts_donation_id_hub_id_key UNIQUE (donation_id, hub_id);


--
-- Name: hub_receipts hub_receipts_donation_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_receipts
    ADD CONSTRAINT hub_receipts_donation_id_key UNIQUE (donation_id);


--
-- Name: hub_receipts hub_receipts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_receipts
    ADD CONSTRAINT hub_receipts_pkey PRIMARY KEY (receipt_id);


--
-- Name: hub_receipts hub_receipts_reservation_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_receipts
    ADD CONSTRAINT hub_receipts_reservation_id_key UNIQUE (reservation_id);


--
-- Name: hub_reservations hub_reservations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_reservations
    ADD CONSTRAINT hub_reservations_pkey PRIMARY KEY (reservation_id);


--
-- Name: hub_reservations hub_reservations_reservation_id_donation_id_hub_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_reservations
    ADD CONSTRAINT hub_reservations_reservation_id_donation_id_hub_id_key UNIQUE (reservation_id, donation_id, hub_id);


--
-- Name: listing_eligibility_refresh_jobs listing_eligibility_refresh_j_listing_id_eligibility_genera_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.listing_eligibility_refresh_jobs
    ADD CONSTRAINT listing_eligibility_refresh_j_listing_id_eligibility_genera_key UNIQUE (listing_id, eligibility_generation);


--
-- Name: listing_eligibility_refresh_jobs listing_eligibility_refresh_jobs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.listing_eligibility_refresh_jobs
    ADD CONSTRAINT listing_eligibility_refresh_jobs_pkey PRIMARY KEY (job_id);


--
-- Name: listings listings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.listings
    ADD CONSTRAINT listings_pkey PRIMARY KEY (listing_id);


--
-- Name: ngo_eligibility_refresh_jobs ngo_eligibility_refresh_jobs_ngo_user_id_location_generatio_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ngo_eligibility_refresh_jobs
    ADD CONSTRAINT ngo_eligibility_refresh_jobs_ngo_user_id_location_generatio_key UNIQUE (ngo_user_id, location_generation);


--
-- Name: ngo_eligibility_refresh_jobs ngo_eligibility_refresh_jobs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ngo_eligibility_refresh_jobs
    ADD CONSTRAINT ngo_eligibility_refresh_jobs_pkey PRIMARY KEY (job_id);


--
-- Name: ngo_listing_road_eligibility ngo_listing_road_eligibility_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ngo_listing_road_eligibility
    ADD CONSTRAINT ngo_listing_road_eligibility_pkey PRIMARY KEY (listing_id, ngo_user_id);


--
-- Name: ngo_profiles ngo_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ngo_profiles
    ADD CONSTRAINT ngo_profiles_pkey PRIMARY KEY (user_id);


--
-- Name: operation_failure_events operation_failure_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.operation_failure_events
    ADD CONSTRAINT operation_failure_events_pkey PRIMARY KEY (failure_id);


--
-- Name: pickup_route_stops pickup_route_stops_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_route_stops
    ADD CONSTRAINT pickup_route_stops_pkey PRIMARY KEY (route_id, stop_order);


--
-- Name: pickup_route_stops pickup_route_stops_route_id_task_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_route_stops
    ADD CONSTRAINT pickup_route_stops_route_id_task_id_key UNIQUE (route_id, task_id);


--
-- Name: pickup_routes pickup_routes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_routes
    ADD CONSTRAINT pickup_routes_pkey PRIMARY KEY (route_id);


--
-- Name: pickup_routes pickup_routes_route_id_ngo_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_routes
    ADD CONSTRAINT pickup_routes_route_id_ngo_user_id_key UNIQUE (route_id, ngo_user_id);


--
-- Name: pickup_tasks pickup_tasks_claim_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_tasks
    ADD CONSTRAINT pickup_tasks_claim_id_key UNIQUE (claim_id);


--
-- Name: pickup_tasks pickup_tasks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_tasks
    ADD CONSTRAINT pickup_tasks_pkey PRIMARY KEY (task_id);


--
-- Name: road_network_coverage road_network_coverage_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.road_network_coverage
    ADD CONSTRAINT road_network_coverage_pkey PRIMARY KEY (network_snapshot_id);


--
-- Name: road_network_edges road_network_edges_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.road_network_edges
    ADD CONSTRAINT road_network_edges_pkey PRIMARY KEY (source_node, target_node);


--
-- Name: road_network_nodes road_network_nodes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.road_network_nodes
    ADD CONSTRAINT road_network_nodes_pkey PRIMARY KEY (osm_node_id);


--
-- Name: user_profiles user_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_profiles
    ADD CONSTRAINT user_profiles_pkey PRIMARY KEY (user_id);


--
-- Name: user_profiles user_profiles_user_id_role_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_profiles
    ADD CONSTRAINT user_profiles_user_id_role_key UNIQUE (user_id, role);


--
-- Name: vehicles vehicles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vehicles
    ADD CONSTRAINT vehicles_pkey PRIMARY KEY (vehicle_id);


--
-- Name: vehicles vehicles_vehicle_id_ngo_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vehicles
    ADD CONSTRAINT vehicles_vehicle_id_ngo_user_id_key UNIQUE (vehicle_id, ngo_user_id);


--
-- Name: cases cases_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.cases
    ADD CONSTRAINT cases_pkey PRIMARY KEY (case_id);


--
-- Name: cases cases_route_id_key; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.cases
    ADD CONSTRAINT cases_route_id_key UNIQUE (route_id);


--
-- Name: config config_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.config
    ADD CONSTRAINT config_pkey PRIMARY KEY (singleton);


--
-- Name: evidence evidence_case_id_version_key; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.evidence
    ADD CONSTRAINT evidence_case_id_version_key UNIQUE (case_id, version);


--
-- Name: evidence evidence_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.evidence
    ADD CONSTRAINT evidence_pkey PRIMARY KEY (evidence_id);


--
-- Name: finalizations finalizations_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.finalizations
    ADD CONSTRAINT finalizations_pkey PRIMARY KEY (route_id);


--
-- Name: incidents incidents_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.incidents
    ADD CONSTRAINT incidents_pkey PRIMARY KEY (incident_id);


--
-- Name: items items_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.items
    ADD CONSTRAINT items_pkey PRIMARY KEY (case_id, task_id);


--
-- Name: operators operators_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.operators
    ADD CONSTRAINT operators_pkey PRIMARY KEY (login_name);


--
-- Name: permits permits_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.permits
    ADD CONSTRAINT permits_pkey PRIMARY KEY (task_id);


--
-- Name: releases releases_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.releases
    ADD CONSTRAINT releases_pkey PRIMARY KEY (case_id, task_id);


--
-- Name: requests requests_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.requests
    ADD CONSTRAINT requests_pkey PRIMARY KEY (actor_key, request_id);


--
-- Name: test_runs test_runs_pkey; Type: CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.test_runs
    ADD CONSTRAINT test_runs_pkey PRIMARY KEY (run_id);


--
-- Name: bindings bindings_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.bindings
    ADD CONSTRAINT bindings_pkey PRIMARY KEY (route_id);


--
-- Name: cancelled_stop_history cancelled_stop_history_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.cancelled_stop_history
    ADD CONSTRAINT cancelled_stop_history_pkey PRIMARY KEY (route_id, task_id);


--
-- Name: candidates candidates_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.candidates
    ADD CONSTRAINT candidates_pkey PRIMARY KEY (candidate_id);


--
-- Name: candidates candidates_request_id_key; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.candidates
    ADD CONSTRAINT candidates_request_id_key UNIQUE (request_id);


--
-- Name: deferred_events deferred_events_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.deferred_events
    ADD CONSTRAINT deferred_events_pkey PRIMARY KEY (event_id);


--
-- Name: deferred_release_permits deferred_release_permits_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.deferred_release_permits
    ADD CONSTRAINT deferred_release_permits_pkey PRIMARY KEY (task_id, transaction_id);


--
-- Name: deferred_requests deferred_requests_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.deferred_requests
    ADD CONSTRAINT deferred_requests_pkey PRIMARY KEY (ngo_id, request_id);


--
-- Name: deferred_stops deferred_stops_ngo_id_request_id_key; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.deferred_stops
    ADD CONSTRAINT deferred_stops_ngo_id_request_id_key UNIQUE (ngo_id, request_id);


--
-- Name: deferred_stops deferred_stops_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.deferred_stops
    ADD CONSTRAINT deferred_stops_pkey PRIMARY KEY (route_id, task_id);


--
-- Name: detached_stops detached_stops_ngo_id_request_id_key; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.detached_stops
    ADD CONSTRAINT detached_stops_ngo_id_request_id_key UNIQUE (ngo_id, request_id);


--
-- Name: detached_stops detached_stops_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.detached_stops
    ADD CONSTRAINT detached_stops_pkey PRIMARY KEY (route_id, task_id);


--
-- Name: graphs graphs_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.graphs
    ADD CONSTRAINT graphs_pkey PRIMARY KEY (graph_id);


--
-- Name: graphs graphs_request_id_key; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.graphs
    ADD CONSTRAINT graphs_request_id_key UNIQUE (request_id);


--
-- Name: items items_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.items
    ADD CONSTRAINT items_pkey PRIMARY KEY (route_id, task_id);


--
-- Name: items items_route_id_ordinal_key; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.items
    ADD CONSTRAINT items_route_id_ordinal_key UNIQUE (route_id, ordinal);


--
-- Name: legacy_inflight legacy_inflight_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.legacy_inflight
    ADD CONSTRAINT legacy_inflight_pkey PRIMARY KEY (task_id);


--
-- Name: matrices matrices_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.matrices
    ADD CONSTRAINT matrices_pkey PRIMARY KEY (matrix_id);


--
-- Name: matrices matrices_request_id_key; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.matrices
    ADD CONSTRAINT matrices_request_id_key UNIQUE (request_id);


--
-- Name: mixed_route_closures mixed_route_closures_ngo_id_request_id_key; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.mixed_route_closures
    ADD CONSTRAINT mixed_route_closures_ngo_id_request_id_key UNIQUE (ngo_id, request_id);


--
-- Name: mixed_route_closures mixed_route_closures_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.mixed_route_closures
    ADD CONSTRAINT mixed_route_closures_pkey PRIMARY KEY (route_id);


--
-- Name: policies policies_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.policies
    ADD CONSTRAINT policies_pkey PRIMARY KEY (policy_id);


--
-- Name: policies policies_request_id_key; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.policies
    ADD CONSTRAINT policies_request_id_key UNIQUE (request_id);


--
-- Name: requests requests_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.requests
    ADD CONSTRAINT requests_pkey PRIMARY KEY (ngo_id, request_id);


--
-- Name: snapshots snapshots_ngo_id_request_id_key; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.snapshots
    ADD CONSTRAINT snapshots_ngo_id_request_id_key UNIQUE (ngo_id, request_id);


--
-- Name: snapshots snapshots_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.snapshots
    ADD CONSTRAINT snapshots_pkey PRIMARY KEY (snapshot_id);


--
-- Name: validations validations_pkey; Type: CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.validations
    ADD CONSTRAINT validations_pkey PRIMARY KEY (candidate_id);


--
-- Name: idx_active_lease_expiry; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_active_lease_expiry ON public.claim_leases USING btree (expires_at) WHERE (lease_status = 'ACTIVE'::text);


--
-- Name: idx_audit_entity; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_audit_entity ON public.audit_events USING btree (entity_type, entity_id, occurred_at);


--
-- Name: idx_audit_request; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_audit_request ON public.audit_events USING btree (request_id);


--
-- Name: idx_donation_images_owner_donation; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_donation_images_owner_donation ON public.donation_images USING btree (owner_user_id, donation_id, created_at);


--
-- Name: idx_donations_donor; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_donations_donor ON public.donations USING btree (donor_user_id);


--
-- Name: idx_items_donation; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_items_donation ON public.donation_items USING btree (donation_id);


--
-- Name: idx_ngo_listing_road_ngo; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_ngo_listing_road_ngo ON public.ngo_listing_road_eligibility USING btree (ngo_user_id) WHERE (outcome = 'ELIGIBLE'::text);


--
-- Name: idx_road_network_edges_edge_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_road_network_edges_edge_id ON public.road_network_edges USING btree (edge_id);


--
-- Name: ix_community_hubs_admin_onboarding; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX ix_community_hubs_admin_onboarding ON public.community_hubs USING btree (admin_user_id, active_flag, created_at DESC);


--
-- Name: ix_listing_eligibility_refresh_queue; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX ix_listing_eligibility_refresh_queue ON public.listing_eligibility_refresh_jobs USING btree (job_status, requested_at, job_id);


--
-- Name: ix_ngo_eligibility_refresh_queue; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX ix_ngo_eligibility_refresh_queue ON public.ngo_eligibility_refresh_jobs USING btree (job_status, requested_at, job_id);


--
-- Name: operation_failure_claim_request_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX operation_failure_claim_request_unique ON public.operation_failure_events USING btree (actor_user_id, request_id, listing_id, operation_name, reason_code) WHERE ((operation_name = 'claim_listing'::text) AND (actor_user_id IS NOT NULL) AND (request_id IS NOT NULL) AND (listing_id IS NOT NULL));


--
-- Name: pickup_routes_c1_vehicle_busy; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX pickup_routes_c1_vehicle_busy ON public.pickup_routes USING btree (vehicle_id) WHERE (route_status = ANY (ARRAY['DRAFT'::text, 'VALIDATED'::text, 'AUTHORISED'::text, 'IN_PROGRESS'::text]));


--
-- Name: road_network_one_active_operational; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX road_network_one_active_operational ON public.road_network_coverage USING btree ((true)) WHERE (active_flag AND (dataset_kind = 'OPERATIONAL'::text));


--
-- Name: ux_active_batch_member; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_active_batch_member ON public.hub_batch_members USING btree (donation_id) WHERE (membership_status = 'ACTIVE'::text);


--
-- Name: ux_active_claim; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_active_claim ON public.donation_claims USING btree (listing_id) WHERE (claim_status = ANY (ARRAY['ACTIVE'::text, 'RECONCILIATION_REQUIRED'::text]));


--
-- Name: ux_active_reservation; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_active_reservation ON public.hub_reservations USING btree (donation_id) WHERE (reservation_status = 'ACTIVE'::text);


--
-- Name: ux_batch_listing; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_batch_listing ON public.listings USING btree (batch_id) WHERE (source_type = 'HUB_BATCH'::text);


--
-- Name: ux_direct_listing; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_direct_listing ON public.listings USING btree (donation_id) WHERE (source_type = 'DIRECT_DONATION'::text);


--
-- Name: ux_donation_categories_name_ci; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_donation_categories_name_ci ON public.donation_categories USING btree (lower(btrim(category_name)));


--
-- Name: ux_donation_images_display_order; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_donation_images_display_order ON public.donation_images USING btree (donation_id, display_order);


--
-- Name: ux_donation_images_one_per_item; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_donation_images_one_per_item ON public.donation_images USING btree (item_id) WHERE (item_id IS NOT NULL);


--
-- Name: ux_donation_images_primary; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_donation_images_primary ON public.donation_images USING btree (donation_id) WHERE is_primary;


--
-- Name: ux_donation_items_position; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_donation_items_position ON public.donation_items USING btree (donation_id, item_position) WHERE (item_position IS NOT NULL);


--
-- Name: ux_hub_batch_images_primary; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_hub_batch_images_primary ON public.hub_batch_images USING btree (batch_id) WHERE is_primary;


--
-- Name: ux_hub_batch_single_photo; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX ux_hub_batch_single_photo ON public.hub_batch_images USING btree (batch_id);


--
-- Name: vehicles_c1_owner_active; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX vehicles_c1_owner_active ON public.vehicles USING btree (ngo_user_id, active_flag, vehicle_id);


--
-- Name: vehicles_c1_registration_request; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX vehicles_c1_registration_request ON public.vehicles USING btree (ngo_user_id, registration_request_id) WHERE (registration_request_id IS NOT NULL);


--
-- Name: resolution_evidence_latest; Type: INDEX; Schema: resolution_private; Owner: -
--

CREATE UNIQUE INDEX resolution_evidence_latest ON resolution_private.evidence USING btree (case_id, actor_id, task_id, version DESC);


--
-- Name: routing_binding_candidate; Type: INDEX; Schema: routing_private; Owner: -
--

CREATE INDEX routing_binding_candidate ON routing_private.bindings USING btree (candidate_id);


--
-- Name: routing_candidate_snapshot; Type: INDEX; Schema: routing_private; Owner: -
--

CREATE INDEX routing_candidate_snapshot ON routing_private.candidates USING btree (snapshot_id);


--
-- Name: routing_one_task_booking; Type: INDEX; Schema: routing_private; Owner: -
--

CREATE UNIQUE INDEX routing_one_task_booking ON routing_private.items USING btree (task_id) WHERE (released_at IS NULL);


--
-- Name: routing_one_vehicle_booking; Type: INDEX; Schema: routing_private; Owner: -
--

CREATE UNIQUE INDEX routing_one_vehicle_booking ON routing_private.bindings USING btree (vehicle_id) WHERE (closed_at IS NULL);


--
-- Name: pickup_routes c1_route_vehicle_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER c1_route_vehicle_guard BEFORE INSERT OR DELETE OR UPDATE ON public.pickup_routes FOR EACH ROW EXECUTE FUNCTION fleet_private.route_vehicle_guard();


--
-- Name: vehicles c1_vehicle_audit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER c1_vehicle_audit AFTER INSERT OR UPDATE ON public.vehicles FOR EACH ROW EXECUTE FUNCTION fleet_private.audit_vehicle();


--
-- Name: claim_reconciliation_evidence coordination_evidence_immutable; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER coordination_evidence_immutable BEFORE DELETE OR UPDATE ON public.claim_reconciliation_evidence FOR EACH ROW EXECUTE FUNCTION routing_private.coord_immutable_evidence();


--
-- Name: donations donations_lifecycle_at_commit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE CONSTRAINT TRIGGER donations_lifecycle_at_commit AFTER INSERT OR UPDATE ON public.donations DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.geolock_validate_donation_at_commit();


--
-- Name: donations donations_require_photo_at_commit; Type: TRIGGER; Schema: public; Owner: -
--

CREATE CONSTRAINT TRIGGER donations_require_photo_at_commit AFTER INSERT ON public.donations DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.require_donation_photo_before_commit();


--
-- Name: audit_events resolution_audit_provenance; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER resolution_audit_provenance BEFORE INSERT ON public.audit_events FOR EACH ROW EXECUTE FUNCTION resolution_private.audit_provenance();


--
-- Name: pickup_tasks resolution_test_scope; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER resolution_test_scope BEFORE UPDATE OF task_status ON public.pickup_tasks FOR EACH ROW EXECUTE FUNCTION resolution_private.test_scope_guard();


--
-- Name: road_network_coverage routing_graph_freeze; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER routing_graph_freeze BEFORE INSERT OR DELETE OR UPDATE ON public.road_network_coverage FOR EACH ROW EXECUTE FUNCTION routing_private.freeze_network();


--
-- Name: road_network_edges routing_graph_freeze; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER routing_graph_freeze BEFORE INSERT OR DELETE OR UPDATE ON public.road_network_edges FOR EACH ROW EXECUTE FUNCTION routing_private.freeze_network();


--
-- Name: road_network_nodes routing_graph_freeze; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER routing_graph_freeze BEFORE INSERT OR DELETE OR UPDATE ON public.road_network_nodes FOR EACH ROW EXECUTE FUNCTION routing_private.freeze_network();


--
-- Name: road_network_coverage routing_graph_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER routing_graph_truncate BEFORE TRUNCATE ON public.road_network_coverage FOR EACH STATEMENT EXECUTE FUNCTION routing_private.freeze_network();


--
-- Name: road_network_edges routing_graph_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER routing_graph_truncate BEFORE TRUNCATE ON public.road_network_edges FOR EACH STATEMENT EXECUTE FUNCTION routing_private.freeze_network();


--
-- Name: road_network_nodes routing_graph_truncate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER routing_graph_truncate BEFORE TRUNCATE ON public.road_network_nodes FOR EACH STATEMENT EXECUTE FUNCTION routing_private.freeze_network();


--
-- Name: pickup_tasks routing_task_authority; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER routing_task_authority BEFORE UPDATE OF task_status ON public.pickup_tasks FOR EACH ROW EXECUTE FUNCTION routing_private.task_guard();


--
-- Name: audit_events trg_audit_append_only; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_audit_append_only BEFORE DELETE OR UPDATE ON public.audit_events FOR EACH ROW EXECUTE FUNCTION public.prevent_audit_mutation();


--
-- Name: hub_batches trg_batch_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_batch_guard BEFORE DELETE OR UPDATE ON public.hub_batches FOR EACH ROW EXECUTE FUNCTION public.guard_batch_immutability();


--
-- Name: donations trg_donation_road_node; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_donation_road_node BEFORE INSERT ON public.donations FOR EACH ROW EXECUTE FUNCTION public.geolock_assign_road_node();


--
-- Name: donations trg_donation_transition; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_donation_transition BEFORE UPDATE ON public.donations FOR EACH ROW EXECUTE FUNCTION public.enforce_donation_transition();


--
-- Name: community_hubs trg_hub_location_sync; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_hub_location_sync AFTER UPDATE ON public.community_hubs FOR EACH ROW EXECUTE FUNCTION public.geolock_hub_location_sync();


--
-- Name: hub_reservations trg_hub_reservation_opening_hours; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_hub_reservation_opening_hours BEFORE INSERT ON public.hub_reservations FOR EACH ROW EXECUTE FUNCTION public.geolock_require_hub_open();


--
-- Name: hub_reservations trg_hub_reservation_route; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_hub_reservation_route BEFORE INSERT ON public.hub_reservations FOR EACH ROW EXECUTE FUNCTION public.geolock_require_hub_route();


--
-- Name: community_hubs trg_hub_road_node; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_hub_road_node BEFORE INSERT OR UPDATE OF latitude, longitude, road_node_id ON public.community_hubs FOR EACH ROW EXECUTE FUNCTION public.geolock_assign_road_node();


--
-- Name: donation_items trg_items_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_items_guard BEFORE INSERT OR DELETE OR UPDATE ON public.donation_items FOR EACH ROW EXECUTE FUNCTION public.guard_donation_items();


--
-- Name: donation_items trg_items_position; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_items_position BEFORE INSERT ON public.donation_items FOR EACH ROW EXECUTE FUNCTION public.geolock_assign_donation_item_position();


--
-- Name: listings trg_listing_road_eligibility; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_listing_road_eligibility AFTER INSERT OR UPDATE ON public.listings FOR EACH ROW EXECUTE FUNCTION public.geolock_listing_eligibility_trigger();


--
-- Name: listings trg_listing_transition; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_listing_transition BEFORE UPDATE ON public.listings FOR EACH ROW EXECUTE FUNCTION public.enforce_listing_transition();


--
-- Name: hub_batch_members trg_members_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_members_guard BEFORE INSERT OR DELETE OR UPDATE ON public.hub_batch_members FOR EACH ROW EXECUTE FUNCTION public.guard_batch_immutability();


--
-- Name: user_profiles trg_role_immutable; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_role_immutable BEFORE UPDATE ON public.user_profiles FOR EACH ROW EXECUTE FUNCTION public.prevent_role_change();


--
-- Name: vehicles trg_vehicle_depot_node; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_vehicle_depot_node BEFORE INSERT OR UPDATE OF depot_road_node_id, ngo_user_id ON public.vehicles FOR EACH ROW EXECUTE FUNCTION public.geolock_assign_vehicle_depot();


--
-- Name: vehicles zz_c1_vehicle_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER zz_c1_vehicle_guard BEFORE INSERT OR DELETE OR UPDATE ON public.vehicles FOR EACH ROW EXECUTE FUNCTION fleet_private.vehicle_guard();


--
-- Name: listings zz_listing_eligibility_generation; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER zz_listing_eligibility_generation BEFORE INSERT OR UPDATE ON public.listings FOR EACH ROW EXECUTE FUNCTION public.geolock_prepare_listing_eligibility();


--
-- Name: evidence immutable_evidence; Type: TRIGGER; Schema: resolution_private; Owner: -
--

CREATE TRIGGER immutable_evidence BEFORE DELETE OR UPDATE ON resolution_private.evidence FOR EACH ROW EXECUTE FUNCTION resolution_private.immutable();


--
-- Name: incidents immutable_incidents; Type: TRIGGER; Schema: resolution_private; Owner: -
--

CREATE TRIGGER immutable_incidents BEFORE DELETE OR UPDATE ON resolution_private.incidents FOR EACH ROW EXECUTE FUNCTION resolution_private.immutable();


--
-- Name: requests immutable_receipts; Type: TRIGGER; Schema: resolution_private; Owner: -
--

CREATE TRIGGER immutable_receipts BEFORE DELETE OR UPDATE ON resolution_private.requests FOR EACH ROW EXECUTE FUNCTION resolution_private.immutable();


--
-- Name: releases immutable_releases; Type: TRIGGER; Schema: resolution_private; Owner: -
--

CREATE TRIGGER immutable_releases BEFORE DELETE OR UPDATE ON resolution_private.releases FOR EACH ROW EXECUTE FUNCTION resolution_private.immutable();


--
-- Name: test_runs immutable_test_runs; Type: TRIGGER; Schema: resolution_private; Owner: -
--

CREATE TRIGGER immutable_test_runs BEFORE DELETE OR UPDATE ON resolution_private.test_runs FOR EACH ROW EXECUTE FUNCTION resolution_private.immutable();


--
-- Name: deferred_events deferred_event_immutable; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER deferred_event_immutable BEFORE DELETE OR UPDATE ON routing_private.deferred_events FOR EACH ROW EXECUTE FUNCTION routing_private.reject_private_history_mutation();


--
-- Name: deferred_requests deferred_request_immutable; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER deferred_request_immutable BEFORE DELETE OR UPDATE ON routing_private.deferred_requests FOR EACH ROW EXECUTE FUNCTION routing_private.reject_private_history_mutation();


--
-- Name: deferred_stops deferred_stop_event; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER deferred_stop_event AFTER INSERT OR UPDATE ON routing_private.deferred_stops FOR EACH ROW EXECUTE FUNCTION routing_private.record_deferred_event();


--
-- Name: deferred_stops deferred_stop_transition; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER deferred_stop_transition BEFORE DELETE OR UPDATE ON routing_private.deferred_stops FOR EACH ROW EXECUTE FUNCTION routing_private.guard_deferred_transition();


--
-- Name: cancelled_stop_history immutable; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE OR TRUNCATE ON routing_private.cancelled_stop_history FOR EACH STATEMENT EXECUTE FUNCTION routing_private.append_only();


--
-- Name: candidates immutable; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE OR TRUNCATE ON routing_private.candidates FOR EACH STATEMENT EXECUTE FUNCTION routing_private.append_only();


--
-- Name: detached_stops immutable; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE OR TRUNCATE ON routing_private.detached_stops FOR EACH STATEMENT EXECUTE FUNCTION routing_private.append_only();


--
-- Name: graphs immutable; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE OR TRUNCATE ON routing_private.graphs FOR EACH STATEMENT EXECUTE FUNCTION routing_private.append_only();


--
-- Name: matrices immutable; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE OR TRUNCATE ON routing_private.matrices FOR EACH STATEMENT EXECUTE FUNCTION routing_private.append_only();


--
-- Name: policies immutable; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE OR TRUNCATE ON routing_private.policies FOR EACH STATEMENT EXECUTE FUNCTION routing_private.append_only();


--
-- Name: validations immutable; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER immutable BEFORE DELETE OR UPDATE OR TRUNCATE ON routing_private.validations FOR EACH STATEMENT EXECUTE FUNCTION routing_private.append_only();


--
-- Name: mixed_route_closures mixed_route_closure_immutable; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER mixed_route_closure_immutable BEFORE DELETE OR UPDATE ON routing_private.mixed_route_closures FOR EACH ROW EXECUTE FUNCTION routing_private.reject_private_history_mutation();


--
-- Name: items routing_mark_deferred_collection; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER routing_mark_deferred_collection AFTER UPDATE OF collected_at ON routing_private.items FOR EACH ROW EXECUTE FUNCTION routing_private.mark_deferred_collection();


--
-- Name: snapshots snapshot_no_truncate; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER snapshot_no_truncate BEFORE TRUNCATE ON routing_private.snapshots FOR EACH STATEMENT EXECUTE FUNCTION routing_private.append_only();


--
-- Name: snapshots snapshot_seal_guard; Type: TRIGGER; Schema: routing_private; Owner: -
--

CREATE TRIGGER snapshot_seal_guard BEFORE DELETE OR UPDATE ON routing_private.snapshots FOR EACH ROW EXECUTE FUNCTION routing_private.snapshot_guard();


--
-- Name: active_task_route_assignments active_task_route_assignments_route_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_task_route_assignments
    ADD CONSTRAINT active_task_route_assignments_route_id_fkey FOREIGN KEY (route_id) REFERENCES public.pickup_routes(route_id);


--
-- Name: active_task_route_assignments active_task_route_assignments_task_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.active_task_route_assignments
    ADD CONSTRAINT active_task_route_assignments_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: audit_events audit_events_actor_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_events
    ADD CONSTRAINT audit_events_actor_user_id_fkey FOREIGN KEY (actor_user_id) REFERENCES auth.users(id);


--
-- Name: claim_cancellation_requests claim_cancellation_requests_claim_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_cancellation_requests
    ADD CONSTRAINT claim_cancellation_requests_claim_id_fkey FOREIGN KEY (claim_id) REFERENCES public.donation_claims(claim_id);


--
-- Name: claim_leases claim_leases_claim_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_leases
    ADD CONSTRAINT claim_leases_claim_id_fkey FOREIGN KEY (claim_id) REFERENCES public.donation_claims(claim_id);


--
-- Name: claim_reconciliation_cases claim_reconciliation_cases_claim_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_reconciliation_cases
    ADD CONSTRAINT claim_reconciliation_cases_claim_id_fkey FOREIGN KEY (claim_id) REFERENCES public.donation_claims(claim_id);


--
-- Name: claim_reconciliation_cases claim_reconciliation_cases_listing_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_reconciliation_cases
    ADD CONSTRAINT claim_reconciliation_cases_listing_id_fkey FOREIGN KEY (listing_id) REFERENCES public.listings(listing_id);


--
-- Name: claim_reconciliation_evidence claim_reconciliation_evidence_case_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_reconciliation_evidence
    ADD CONSTRAINT claim_reconciliation_evidence_case_id_fkey FOREIGN KEY (case_id) REFERENCES public.claim_reconciliation_cases(case_id);


--
-- Name: claim_requests claim_requests_listing_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_requests
    ADD CONSTRAINT claim_requests_listing_id_fkey FOREIGN KEY (listing_id) REFERENCES public.listings(listing_id);


--
-- Name: claim_requests claim_requests_ngo_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_requests
    ADD CONSTRAINT claim_requests_ngo_user_id_fkey FOREIGN KEY (ngo_user_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: community_hubs community_hubs_admin_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.community_hubs
    ADD CONSTRAINT community_hubs_admin_user_id_fkey FOREIGN KEY (admin_user_id) REFERENCES public.hub_admin_profiles(user_id);


--
-- Name: donation_claims donation_claims_listing_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_claims
    ADD CONSTRAINT donation_claims_listing_id_fkey FOREIGN KEY (listing_id) REFERENCES public.listings(listing_id);


--
-- Name: donation_claims donation_claims_ngo_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_claims
    ADD CONSTRAINT donation_claims_ngo_user_id_fkey FOREIGN KEY (ngo_user_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: donation_claims donation_claims_request_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_claims
    ADD CONSTRAINT donation_claims_request_id_fkey FOREIGN KEY (request_id) REFERENCES public.claim_requests(request_id);


--
-- Name: donation_create_requests donation_create_requests_donation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_create_requests
    ADD CONSTRAINT donation_create_requests_donation_id_fkey FOREIGN KEY (donation_id) REFERENCES public.donations(donation_id);


--
-- Name: donation_create_requests donation_create_requests_donor_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_create_requests
    ADD CONSTRAINT donation_create_requests_donor_user_id_fkey FOREIGN KEY (donor_user_id) REFERENCES auth.users(id);


--
-- Name: donation_images donation_images_donation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_images
    ADD CONSTRAINT donation_images_donation_id_fkey FOREIGN KEY (donation_id) REFERENCES public.donations(donation_id) ON DELETE CASCADE;


--
-- Name: donation_images donation_images_item_same_donation_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_images
    ADD CONSTRAINT donation_images_item_same_donation_fkey FOREIGN KEY (item_id, donation_id) REFERENCES public.donation_items(item_id, donation_id);


--
-- Name: donation_images donation_images_owner_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_images
    ADD CONSTRAINT donation_images_owner_user_id_fkey FOREIGN KEY (owner_user_id) REFERENCES auth.users(id);


--
-- Name: donation_items donation_items_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_items
    ADD CONSTRAINT donation_items_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.donation_categories(category_id);


--
-- Name: donation_items donation_items_donation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donation_items
    ADD CONSTRAINT donation_items_donation_id_fkey FOREIGN KEY (donation_id) REFERENCES public.donations(donation_id);


--
-- Name: donations donations_donor_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donations
    ADD CONSTRAINT donations_donor_user_id_fkey FOREIGN KEY (donor_user_id) REFERENCES public.donor_profiles(user_id);


--
-- Name: donor_profiles donor_profiles_user_id_role_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.donor_profiles
    ADD CONSTRAINT donor_profiles_user_id_role_fkey FOREIGN KEY (user_id, role) REFERENCES public.user_profiles(user_id, role);


--
-- Name: claim_requests fk_request_result; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.claim_requests
    ADD CONSTRAINT fk_request_result FOREIGN KEY (result_claim_id) REFERENCES public.donation_claims(claim_id);


--
-- Name: hub_accepted_categories hub_accepted_categories_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_accepted_categories
    ADD CONSTRAINT hub_accepted_categories_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.donation_categories(category_id);


--
-- Name: hub_accepted_categories hub_accepted_categories_hub_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_accepted_categories
    ADD CONSTRAINT hub_accepted_categories_hub_id_fkey FOREIGN KEY (hub_id) REFERENCES public.community_hubs(hub_id);


--
-- Name: hub_admin_profiles hub_admin_profiles_user_id_role_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_admin_profiles
    ADD CONSTRAINT hub_admin_profiles_user_id_role_fkey FOREIGN KEY (user_id, role) REFERENCES public.user_profiles(user_id, role);


--
-- Name: hub_batch_images hub_batch_images_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batch_images
    ADD CONSTRAINT hub_batch_images_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.hub_batches(batch_id) ON DELETE CASCADE;


--
-- Name: hub_batch_images hub_batch_images_owner_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batch_images
    ADD CONSTRAINT hub_batch_images_owner_user_id_fkey FOREIGN KEY (owner_user_id) REFERENCES auth.users(id);


--
-- Name: hub_batch_members hub_batch_members_batch_id_hub_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batch_members
    ADD CONSTRAINT hub_batch_members_batch_id_hub_id_fkey FOREIGN KEY (batch_id, hub_id) REFERENCES public.hub_batches(batch_id, hub_id);


--
-- Name: hub_batch_members hub_batch_members_donation_id_hub_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batch_members
    ADD CONSTRAINT hub_batch_members_donation_id_hub_id_fkey FOREIGN KEY (donation_id, hub_id) REFERENCES public.hub_inventory(donation_id, hub_id);


--
-- Name: hub_batches hub_batches_batch_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batches
    ADD CONSTRAINT hub_batches_batch_category_id_fkey FOREIGN KEY (batch_category_id) REFERENCES public.donation_categories(category_id);


--
-- Name: hub_batches hub_batches_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batches
    ADD CONSTRAINT hub_batches_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.hub_admin_profiles(user_id);


--
-- Name: hub_batches hub_batches_hub_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_batches
    ADD CONSTRAINT hub_batches_hub_id_fkey FOREIGN KEY (hub_id) REFERENCES public.community_hubs(hub_id);


--
-- Name: hub_inventory hub_inventory_donation_id_hub_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_inventory
    ADD CONSTRAINT hub_inventory_donation_id_hub_id_fkey FOREIGN KEY (donation_id, hub_id) REFERENCES public.hub_receipts(donation_id, hub_id);


--
-- Name: hub_receipts hub_receipts_received_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_receipts
    ADD CONSTRAINT hub_receipts_received_by_fkey FOREIGN KEY (received_by) REFERENCES public.hub_admin_profiles(user_id);


--
-- Name: hub_receipts hub_receipts_reservation_id_donation_id_hub_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_receipts
    ADD CONSTRAINT hub_receipts_reservation_id_donation_id_hub_id_fkey FOREIGN KEY (reservation_id, donation_id, hub_id) REFERENCES public.hub_reservations(reservation_id, donation_id, hub_id);


--
-- Name: hub_reservations hub_reservations_donation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_reservations
    ADD CONSTRAINT hub_reservations_donation_id_fkey FOREIGN KEY (donation_id) REFERENCES public.donations(donation_id);


--
-- Name: hub_reservations hub_reservations_hub_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.hub_reservations
    ADD CONSTRAINT hub_reservations_hub_id_fkey FOREIGN KEY (hub_id) REFERENCES public.community_hubs(hub_id);


--
-- Name: listing_eligibility_refresh_jobs listing_eligibility_refresh_jobs_expected_snapshot_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.listing_eligibility_refresh_jobs
    ADD CONSTRAINT listing_eligibility_refresh_jobs_expected_snapshot_id_fkey FOREIGN KEY (expected_snapshot_id) REFERENCES public.road_network_coverage(network_snapshot_id);


--
-- Name: listing_eligibility_refresh_jobs listing_eligibility_refresh_jobs_listing_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.listing_eligibility_refresh_jobs
    ADD CONSTRAINT listing_eligibility_refresh_jobs_listing_id_fkey FOREIGN KEY (listing_id) REFERENCES public.listings(listing_id) ON DELETE CASCADE;


--
-- Name: listings listings_batch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.listings
    ADD CONSTRAINT listings_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES public.hub_batches(batch_id);


--
-- Name: listings listings_donation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.listings
    ADD CONSTRAINT listings_donation_id_fkey FOREIGN KEY (donation_id) REFERENCES public.donations(donation_id);


--
-- Name: ngo_eligibility_refresh_jobs ngo_eligibility_refresh_jobs_expected_snapshot_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ngo_eligibility_refresh_jobs
    ADD CONSTRAINT ngo_eligibility_refresh_jobs_expected_snapshot_id_fkey FOREIGN KEY (expected_snapshot_id) REFERENCES public.road_network_coverage(network_snapshot_id);


--
-- Name: ngo_eligibility_refresh_jobs ngo_eligibility_refresh_jobs_ngo_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ngo_eligibility_refresh_jobs
    ADD CONSTRAINT ngo_eligibility_refresh_jobs_ngo_user_id_fkey FOREIGN KEY (ngo_user_id) REFERENCES public.ngo_profiles(user_id) ON DELETE CASCADE;


--
-- Name: ngo_listing_road_eligibility ngo_listing_road_eligibility_listing_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ngo_listing_road_eligibility
    ADD CONSTRAINT ngo_listing_road_eligibility_listing_id_fkey FOREIGN KEY (listing_id) REFERENCES public.listings(listing_id);


--
-- Name: ngo_listing_road_eligibility ngo_listing_road_eligibility_network_snapshot_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ngo_listing_road_eligibility
    ADD CONSTRAINT ngo_listing_road_eligibility_network_snapshot_id_fkey FOREIGN KEY (network_snapshot_id) REFERENCES public.road_network_coverage(network_snapshot_id);


--
-- Name: ngo_listing_road_eligibility ngo_listing_road_eligibility_ngo_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ngo_listing_road_eligibility
    ADD CONSTRAINT ngo_listing_road_eligibility_ngo_user_id_fkey FOREIGN KEY (ngo_user_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: ngo_profiles ngo_profiles_user_id_role_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ngo_profiles
    ADD CONSTRAINT ngo_profiles_user_id_role_fkey FOREIGN KEY (user_id, role) REFERENCES public.user_profiles(user_id, role);


--
-- Name: pickup_route_stops pickup_route_stops_route_id_ngo_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_route_stops
    ADD CONSTRAINT pickup_route_stops_route_id_ngo_user_id_fkey FOREIGN KEY (route_id, ngo_user_id) REFERENCES public.pickup_routes(route_id, ngo_user_id);


--
-- Name: pickup_route_stops pickup_route_stops_task_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_route_stops
    ADD CONSTRAINT pickup_route_stops_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: pickup_routes pickup_routes_ngo_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_routes
    ADD CONSTRAINT pickup_routes_ngo_user_id_fkey FOREIGN KEY (ngo_user_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: pickup_routes pickup_routes_vehicle_id_ngo_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_routes
    ADD CONSTRAINT pickup_routes_vehicle_id_ngo_user_id_fkey FOREIGN KEY (vehicle_id, ngo_user_id) REFERENCES public.vehicles(vehicle_id, ngo_user_id);


--
-- Name: pickup_tasks pickup_tasks_claim_id_listing_id_ngo_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pickup_tasks
    ADD CONSTRAINT pickup_tasks_claim_id_listing_id_ngo_user_id_fkey FOREIGN KEY (claim_id, listing_id, ngo_user_id) REFERENCES public.donation_claims(claim_id, listing_id, ngo_user_id);


--
-- Name: road_network_edges road_network_edges_source_node_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.road_network_edges
    ADD CONSTRAINT road_network_edges_source_node_fkey FOREIGN KEY (source_node) REFERENCES public.road_network_nodes(osm_node_id) ON DELETE CASCADE;


--
-- Name: road_network_nodes road_network_nodes_network_snapshot_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.road_network_nodes
    ADD CONSTRAINT road_network_nodes_network_snapshot_id_fkey FOREIGN KEY (network_snapshot_id) REFERENCES public.road_network_coverage(network_snapshot_id);


--
-- Name: user_profiles user_profiles_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.user_profiles
    ADD CONSTRAINT user_profiles_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: vehicles vehicles_ngo_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vehicles
    ADD CONSTRAINT vehicles_ngo_user_id_fkey FOREIGN KEY (ngo_user_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: cases cases_ngo_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.cases
    ADD CONSTRAINT cases_ngo_id_fkey FOREIGN KEY (ngo_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: cases cases_route_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.cases
    ADD CONSTRAINT cases_route_id_fkey FOREIGN KEY (route_id) REFERENCES routing_private.bindings(route_id);


--
-- Name: evidence evidence_actor_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.evidence
    ADD CONSTRAINT evidence_actor_id_fkey FOREIGN KEY (actor_id) REFERENCES public.user_profiles(user_id);


--
-- Name: evidence evidence_case_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.evidence
    ADD CONSTRAINT evidence_case_id_fkey FOREIGN KEY (case_id) REFERENCES resolution_private.cases(case_id);


--
-- Name: evidence evidence_task_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.evidence
    ADD CONSTRAINT evidence_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: finalizations finalizations_case_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.finalizations
    ADD CONSTRAINT finalizations_case_id_fkey FOREIGN KEY (case_id) REFERENCES resolution_private.cases(case_id);


--
-- Name: finalizations finalizations_route_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.finalizations
    ADD CONSTRAINT finalizations_route_id_fkey FOREIGN KEY (route_id) REFERENCES public.pickup_routes(route_id);


--
-- Name: incidents incidents_actor_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.incidents
    ADD CONSTRAINT incidents_actor_id_fkey FOREIGN KEY (actor_id) REFERENCES public.user_profiles(user_id);


--
-- Name: incidents incidents_case_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.incidents
    ADD CONSTRAINT incidents_case_id_fkey FOREIGN KEY (case_id) REFERENCES resolution_private.cases(case_id);


--
-- Name: incidents incidents_task_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.incidents
    ADD CONSTRAINT incidents_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: items items_case_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.items
    ADD CONSTRAINT items_case_id_fkey FOREIGN KEY (case_id) REFERENCES resolution_private.cases(case_id);


--
-- Name: items items_claim_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.items
    ADD CONSTRAINT items_claim_id_fkey FOREIGN KEY (claim_id) REFERENCES public.donation_claims(claim_id);


--
-- Name: items items_source_actor_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.items
    ADD CONSTRAINT items_source_actor_fkey FOREIGN KEY (source_actor) REFERENCES public.user_profiles(user_id);


--
-- Name: items items_task_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.items
    ADD CONSTRAINT items_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: permits permits_case_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.permits
    ADD CONSTRAINT permits_case_id_fkey FOREIGN KEY (case_id) REFERENCES resolution_private.cases(case_id);


--
-- Name: permits permits_task_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.permits
    ADD CONSTRAINT permits_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: releases releases_case_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.releases
    ADD CONSTRAINT releases_case_id_fkey FOREIGN KEY (case_id) REFERENCES resolution_private.cases(case_id);


--
-- Name: releases releases_task_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.releases
    ADD CONSTRAINT releases_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: test_runs test_runs_ngo_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.test_runs
    ADD CONSTRAINT test_runs_ngo_id_fkey FOREIGN KEY (ngo_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: test_runs test_runs_vehicle_id_fkey; Type: FK CONSTRAINT; Schema: resolution_private; Owner: -
--

ALTER TABLE ONLY resolution_private.test_runs
    ADD CONSTRAINT test_runs_vehicle_id_fkey FOREIGN KEY (vehicle_id) REFERENCES public.vehicles(vehicle_id);


--
-- Name: bindings bindings_candidate_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.bindings
    ADD CONSTRAINT bindings_candidate_id_fkey FOREIGN KEY (candidate_id) REFERENCES routing_private.candidates(candidate_id);


--
-- Name: bindings bindings_ngo_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.bindings
    ADD CONSTRAINT bindings_ngo_id_fkey FOREIGN KEY (ngo_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: bindings bindings_route_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.bindings
    ADD CONSTRAINT bindings_route_id_fkey FOREIGN KEY (route_id) REFERENCES public.pickup_routes(route_id);


--
-- Name: bindings bindings_vehicle_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.bindings
    ADD CONSTRAINT bindings_vehicle_id_fkey FOREIGN KEY (vehicle_id) REFERENCES public.vehicles(vehicle_id);


--
-- Name: cancelled_stop_history cancelled_stop_history_route_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.cancelled_stop_history
    ADD CONSTRAINT cancelled_stop_history_route_id_fkey FOREIGN KEY (route_id) REFERENCES public.pickup_routes(route_id);


--
-- Name: cancelled_stop_history cancelled_stop_history_task_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.cancelled_stop_history
    ADD CONSTRAINT cancelled_stop_history_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: candidates candidates_snapshot_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.candidates
    ADD CONSTRAINT candidates_snapshot_id_fkey FOREIGN KEY (snapshot_id) REFERENCES routing_private.snapshots(snapshot_id);


--
-- Name: deferred_release_permits deferred_release_permits_task_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.deferred_release_permits
    ADD CONSTRAINT deferred_release_permits_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: deferred_requests deferred_requests_ngo_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.deferred_requests
    ADD CONSTRAINT deferred_requests_ngo_id_fkey FOREIGN KEY (ngo_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: deferred_stops deferred_stops_claim_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.deferred_stops
    ADD CONSTRAINT deferred_stops_claim_id_fkey FOREIGN KEY (claim_id) REFERENCES public.donation_claims(claim_id);


--
-- Name: deferred_stops deferred_stops_ngo_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.deferred_stops
    ADD CONSTRAINT deferred_stops_ngo_id_fkey FOREIGN KEY (ngo_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: deferred_stops deferred_stops_route_id_task_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.deferred_stops
    ADD CONSTRAINT deferred_stops_route_id_task_id_fkey FOREIGN KEY (route_id, task_id) REFERENCES routing_private.items(route_id, task_id);


--
-- Name: detached_stops detached_stops_claim_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.detached_stops
    ADD CONSTRAINT detached_stops_claim_id_fkey FOREIGN KEY (claim_id) REFERENCES public.donation_claims(claim_id);


--
-- Name: detached_stops detached_stops_ngo_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.detached_stops
    ADD CONSTRAINT detached_stops_ngo_id_fkey FOREIGN KEY (ngo_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: detached_stops detached_stops_route_id_task_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.detached_stops
    ADD CONSTRAINT detached_stops_route_id_task_id_fkey FOREIGN KEY (route_id, task_id) REFERENCES routing_private.items(route_id, task_id);


--
-- Name: items items_route_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.items
    ADD CONSTRAINT items_route_id_fkey FOREIGN KEY (route_id) REFERENCES routing_private.bindings(route_id);


--
-- Name: items items_task_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.items
    ADD CONSTRAINT items_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: legacy_inflight legacy_inflight_task_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.legacy_inflight
    ADD CONSTRAINT legacy_inflight_task_id_fkey FOREIGN KEY (task_id) REFERENCES public.pickup_tasks(task_id);


--
-- Name: matrices matrices_graph_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.matrices
    ADD CONSTRAINT matrices_graph_id_fkey FOREIGN KEY (graph_id) REFERENCES routing_private.graphs(graph_id);


--
-- Name: mixed_route_closures mixed_route_closures_ngo_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.mixed_route_closures
    ADD CONSTRAINT mixed_route_closures_ngo_id_fkey FOREIGN KEY (ngo_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: mixed_route_closures mixed_route_closures_route_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.mixed_route_closures
    ADD CONSTRAINT mixed_route_closures_route_id_fkey FOREIGN KEY (route_id) REFERENCES public.pickup_routes(route_id);


--
-- Name: snapshots snapshots_matrix_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.snapshots
    ADD CONSTRAINT snapshots_matrix_id_fkey FOREIGN KEY (matrix_id) REFERENCES routing_private.matrices(matrix_id);


--
-- Name: snapshots snapshots_ngo_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.snapshots
    ADD CONSTRAINT snapshots_ngo_id_fkey FOREIGN KEY (ngo_id) REFERENCES public.ngo_profiles(user_id);


--
-- Name: snapshots snapshots_policy_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.snapshots
    ADD CONSTRAINT snapshots_policy_id_fkey FOREIGN KEY (policy_id) REFERENCES routing_private.policies(policy_id);


--
-- Name: validations validations_candidate_id_fkey; Type: FK CONSTRAINT; Schema: routing_private; Owner: -
--

ALTER TABLE ONLY routing_private.validations
    ADD CONSTRAINT validations_candidate_id_fkey FOREIGN KEY (candidate_id) REFERENCES routing_private.candidates(candidate_id);


--
-- Name: active_task_route_assignments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.active_task_route_assignments ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_events; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.audit_events ENABLE ROW LEVEL SECURITY;

--
-- Name: donation_categories category_list_public; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY category_list_public ON public.donation_categories FOR SELECT TO anon USING (active_flag);


--
-- Name: donation_categories category_needs_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY category_needs_read ON public.donation_categories FOR SELECT TO authenticated USING (true);


--
-- Name: claim_cancellation_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.claim_cancellation_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: claim_leases; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.claim_leases ENABLE ROW LEVEL SECURITY;

--
-- Name: claim_reconciliation_cases; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.claim_reconciliation_cases ENABLE ROW LEVEL SECURITY;

--
-- Name: claim_reconciliation_evidence; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.claim_reconciliation_evidence ENABLE ROW LEVEL SECURITY;

--
-- Name: claim_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.claim_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: community_hubs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.community_hubs ENABLE ROW LEVEL SECURITY;

--
-- Name: coordination_config; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.coordination_config ENABLE ROW LEVEL SECURITY;

--
-- Name: donation_cancellation_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.donation_cancellation_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: donation_categories; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.donation_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: donation_claims; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.donation_claims ENABLE ROW LEVEL SECURITY;

--
-- Name: donation_create_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.donation_create_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: donation_images; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.donation_images ENABLE ROW LEVEL SECURITY;

--
-- Name: donation_images donation_images_owner_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY donation_images_owner_read ON public.donation_images FOR SELECT TO authenticated USING (public.can_read_geolock_donation_image(storage_path));


--
-- Name: donation_items; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.donation_items ENABLE ROW LEVEL SECURITY;

--
-- Name: donations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.donations ENABLE ROW LEVEL SECURITY;

--
-- Name: donor_profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.donor_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: donation_images geolock_donation_images_authenticated_read_guard; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY geolock_donation_images_authenticated_read_guard ON public.donation_images AS RESTRICTIVE FOR SELECT TO authenticated USING (public.can_read_geolock_donation_image(storage_path));


--
-- Name: hub_batch_images geolock_hub_batch_images_authenticated_read_guard; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY geolock_hub_batch_images_authenticated_read_guard ON public.hub_batch_images AS RESTRICTIVE FOR SELECT TO authenticated USING (public.can_read_geolock_batch_image(storage_path));


--
-- Name: hub_accepted_categories; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hub_accepted_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: hub_admin_profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hub_admin_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: hub_batch_images; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hub_batch_images ENABLE ROW LEVEL SECURITY;

--
-- Name: hub_batch_images hub_batch_images_owner_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hub_batch_images_owner_read ON public.hub_batch_images FOR SELECT TO authenticated USING (public.can_read_geolock_batch_image(storage_path));


--
-- Name: hub_batch_members; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hub_batch_members ENABLE ROW LEVEL SECURITY;

--
-- Name: hub_batches; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hub_batches ENABLE ROW LEVEL SECURITY;

--
-- Name: hub_inventory; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hub_inventory ENABLE ROW LEVEL SECURITY;

--
-- Name: hub_receipts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hub_receipts ENABLE ROW LEVEL SECURITY;

--
-- Name: hub_reservations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.hub_reservations ENABLE ROW LEVEL SECURITY;

--
-- Name: community_hubs hub_storage_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hub_storage_read ON public.community_hubs FOR SELECT TO authenticated USING (true);


--
-- Name: community_hubs hub_storage_update_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY hub_storage_update_own ON public.community_hubs FOR UPDATE TO authenticated USING ((admin_user_id = auth.uid())) WITH CHECK ((admin_user_id = auth.uid()));


--
-- Name: listing_eligibility_refresh_jobs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.listing_eligibility_refresh_jobs ENABLE ROW LEVEL SECURITY;

--
-- Name: listings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.listings ENABLE ROW LEVEL SECURITY;

--
-- Name: ngo_eligibility_refresh_jobs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ngo_eligibility_refresh_jobs ENABLE ROW LEVEL SECURITY;

--
-- Name: ngo_listing_road_eligibility; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ngo_listing_road_eligibility ENABLE ROW LEVEL SECURITY;

--
-- Name: ngo_profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ngo_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: operation_failure_events; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.operation_failure_events ENABLE ROW LEVEL SECURITY;

--
-- Name: pickup_route_stops; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pickup_route_stops ENABLE ROW LEVEL SECURITY;

--
-- Name: pickup_routes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pickup_routes ENABLE ROW LEVEL SECURITY;

--
-- Name: pickup_tasks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pickup_tasks ENABLE ROW LEVEL SECURITY;

--
-- Name: road_network_coverage; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.road_network_coverage ENABLE ROW LEVEL SECURITY;

--
-- Name: road_network_edges; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.road_network_edges ENABLE ROW LEVEL SECURITY;

--
-- Name: road_network_nodes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.road_network_nodes ENABLE ROW LEVEL SECURITY;

--
-- Name: user_profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.user_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: vehicles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.vehicles ENABLE ROW LEVEL SECURITY;

--
-- Name: cases; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.cases ENABLE ROW LEVEL SECURITY;

--
-- Name: config; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.config ENABLE ROW LEVEL SECURITY;

--
-- Name: evidence; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.evidence ENABLE ROW LEVEL SECURITY;

--
-- Name: finalizations; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.finalizations ENABLE ROW LEVEL SECURITY;

--
-- Name: incidents; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.incidents ENABLE ROW LEVEL SECURITY;

--
-- Name: items; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.items ENABLE ROW LEVEL SECURITY;

--
-- Name: operators; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.operators ENABLE ROW LEVEL SECURITY;

--
-- Name: permits; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.permits ENABLE ROW LEVEL SECURITY;

--
-- Name: releases; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.releases ENABLE ROW LEVEL SECURITY;

--
-- Name: requests; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.requests ENABLE ROW LEVEL SECURITY;

--
-- Name: test_runs; Type: ROW SECURITY; Schema: resolution_private; Owner: -
--

ALTER TABLE resolution_private.test_runs ENABLE ROW LEVEL SECURITY;

--
-- Name: bindings; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.bindings ENABLE ROW LEVEL SECURITY;

--
-- Name: cancelled_stop_history; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.cancelled_stop_history ENABLE ROW LEVEL SECURITY;

--
-- Name: candidates; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.candidates ENABLE ROW LEVEL SECURITY;

--
-- Name: deferred_events; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.deferred_events ENABLE ROW LEVEL SECURITY;

--
-- Name: deferred_release_permits; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.deferred_release_permits ENABLE ROW LEVEL SECURITY;

--
-- Name: deferred_requests; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.deferred_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: deferred_stops; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.deferred_stops ENABLE ROW LEVEL SECURITY;

--
-- Name: detached_stops; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.detached_stops ENABLE ROW LEVEL SECURITY;

--
-- Name: graphs; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.graphs ENABLE ROW LEVEL SECURITY;

--
-- Name: items; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.items ENABLE ROW LEVEL SECURITY;

--
-- Name: legacy_inflight; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.legacy_inflight ENABLE ROW LEVEL SECURITY;

--
-- Name: matrices; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.matrices ENABLE ROW LEVEL SECURITY;

--
-- Name: mixed_route_closures; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.mixed_route_closures ENABLE ROW LEVEL SECURITY;

--
-- Name: policies; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.policies ENABLE ROW LEVEL SECURITY;

--
-- Name: requests; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.requests ENABLE ROW LEVEL SECURITY;

--
-- Name: snapshots; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.snapshots ENABLE ROW LEVEL SECURITY;

--
-- Name: validations; Type: ROW SECURITY; Schema: routing_private; Owner: -
--

ALTER TABLE routing_private.validations ENABLE ROW LEVEL SECURITY;

--
-- PostgreSQL database dump complete
--



-- 3b. Spatial indexes (PostGIS; definitions copied from NEW KLSEL)
SET search_path = public, extensions;
CREATE INDEX idx_road_coverage_gist ON public.road_network_coverage USING gist (coverage_area);
CREATE INDEX idx_road_nodes_geog ON public.road_network_nodes USING gist (geog);

-- 3c. Objects added after 2026-11-29 by migrations 20261130100000 .. 20261203100000
--     (12 forward migrations). Final definitions copied READ-ONLY from the NEW KLSEL catalog on
--     2026-12-10, not by concatenating the migration files: those files carry their own
--     BEGIN/COMMIT, live-state preflight/postflight checks, SET LOCAL/LOCK TABLE statements and a
--     policy INSERT derived from the then-newest row. Superseded intermediate definitions
--     (get_my_notification_feed from 20261201110000/20261201120000, get_my_historical_planning_recovery
--     from 20261201100000) are not repeated; only the deployed final versions appear here.
--     The eight existing functions these migrations replaced are updated in place in section 3.
SELECT pg_catalog.set_config('search_path', '', false);

CREATE SCHEMA handover_private;

-- 20261202100000_early_no_handover: unsuccessful-pickup report columns
ALTER TABLE ONLY public.claim_reconciliation_cases
    ADD COLUMN origin text,
    ADD COLUMN report_reason text,
    ADD COLUMN reported_by uuid,
    ADD COLUMN reported_at timestamp with time zone;
ALTER TABLE ONLY public.claim_reconciliation_cases
    ADD CONSTRAINT claim_reconciliation_origin_check CHECK (((origin IS NULL) OR (origin = 'NGO_REPORTED_NO_HANDOVER'::text)));
ALTER TABLE ONLY public.claim_reconciliation_cases
    ADD CONSTRAINT claim_reconciliation_report_check CHECK ((((origin IS NULL) AND (report_reason IS NULL) AND (reported_by IS NULL) AND (reported_at IS NULL)) OR ((origin = 'NGO_REPORTED_NO_HANDOVER'::text) AND (reported_by IS NOT NULL) AND (reported_at IS NOT NULL) AND (report_reason = ANY (ARRAY['SOURCE_UNAVAILABLE'::text, 'ITEMS_NOT_READY'::text, 'HANDOVER_REFUSED'::text, 'OTHER'::text])))));

CREATE TABLE handover_private.config (
    singleton boolean DEFAULT true NOT NULL,
    activated_at timestamp with time zone NOT NULL,
    ack_window interval DEFAULT '24:00:00'::interval NOT NULL,
    response_window interval DEFAULT '24:00:00'::interval NOT NULL
);
ALTER TABLE ONLY handover_private.config
    ADD CONSTRAINT config_pkey PRIMARY KEY (singleton);
ALTER TABLE ONLY handover_private.config
    ADD CONSTRAINT config_ack_window_check CHECK ((ack_window > '00:00:00'::interval));
ALTER TABLE ONLY handover_private.config
    ADD CONSTRAINT config_response_window_check CHECK ((response_window > '00:00:00'::interval));
ALTER TABLE ONLY handover_private.config
    ADD CONSTRAINT config_singleton_check CHECK (singleton);

CREATE TABLE public.handover_acknowledgements (
    claim_id uuid NOT NULL,
    listing_id uuid NOT NULL,
    source_type text NOT NULL,
    donation_id uuid,
    batch_id uuid,
    hub_id uuid,
    actor_user_id uuid NOT NULL,
    actor_role text NOT NULL,
    handed_over boolean NOT NULL,
    reason text,
    request_id uuid NOT NULL,
    submitted_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL,
    ngo_user_id uuid,
    ngo_collected boolean,
    ngo_note text,
    ngo_request_id uuid,
    ngo_responded_at timestamp with time zone
);
ALTER TABLE ONLY public.handover_acknowledgements
    ADD CONSTRAINT handover_acknowledgements_pkey PRIMARY KEY (claim_id);
ALTER TABLE ONLY public.handover_acknowledgements
    ADD CONSTRAINT handover_acknowledgements_ngo_request_id_key UNIQUE (ngo_request_id);
ALTER TABLE ONLY public.handover_acknowledgements
    ADD CONSTRAINT handover_acknowledgements_request_id_key UNIQUE (request_id);
ALTER TABLE ONLY public.handover_acknowledgements
    ADD CONSTRAINT handover_ack_reason_check CHECK (((handed_over AND (reason IS NULL)) OR ((NOT handed_over) AND (reason = ANY (ARRAY['NGO_DID_NOT_ARRIVE'::text, 'ITEMS_STILL_HERE'::text, 'PARTIAL_HANDOVER'::text, 'OTHER'::text])))));
ALTER TABLE ONLY public.handover_acknowledgements
    ADD CONSTRAINT handover_ack_response_check CHECK ((((ngo_user_id IS NULL) AND (ngo_collected IS NULL) AND (ngo_note IS NULL) AND (ngo_request_id IS NULL) AND (ngo_responded_at IS NULL)) OR ((NOT handed_over) AND (ngo_user_id IS NOT NULL) AND (ngo_collected IS NOT NULL) AND (ngo_request_id IS NOT NULL) AND (ngo_responded_at IS NOT NULL) AND ((ngo_note IS NULL) OR ((char_length(ngo_note) >= 1) AND (char_length(ngo_note) <= 280))))));
ALTER TABLE ONLY public.handover_acknowledgements
    ADD CONSTRAINT handover_ack_source_check CHECK ((((source_type = 'DIRECT_DONATION'::text) AND (donation_id IS NOT NULL) AND (batch_id IS NULL) AND (hub_id IS NULL) AND (actor_role = 'DONOR'::text)) OR ((source_type = 'HUB_BATCH'::text) AND (batch_id IS NOT NULL) AND (donation_id IS NULL) AND (hub_id IS NOT NULL) AND (actor_role = 'HUB_ADMIN'::text))));
ALTER TABLE ONLY public.handover_acknowledgements
    ADD CONSTRAINT handover_acknowledgements_claim_id_fkey FOREIGN KEY (claim_id) REFERENCES public.donation_claims(claim_id);
ALTER TABLE ONLY public.handover_acknowledgements
    ADD CONSTRAINT handover_acknowledgements_listing_id_fkey FOREIGN KEY (listing_id) REFERENCES public.listings(listing_id);

CREATE TABLE routing_private.matrix_arc_paths (
    matrix_id uuid NOT NULL,
    from_node text NOT NULL,
    to_node text NOT NULL,
    edge_ids integer[] NOT NULL,
    distance_km numeric NOT NULL,
    travel_minutes numeric NOT NULL,
    edges_digest text NOT NULL,
    network_snapshot_id text NOT NULL,
    stored_at timestamp with time zone DEFAULT clock_timestamp() NOT NULL
);
ALTER TABLE ONLY routing_private.matrix_arc_paths
    ADD CONSTRAINT matrix_arc_paths_pkey PRIMARY KEY (matrix_id, from_node, to_node);
ALTER TABLE ONLY routing_private.matrix_arc_paths
    ADD CONSTRAINT matrix_arc_paths_check CHECK ((from_node <> to_node));
ALTER TABLE ONLY routing_private.matrix_arc_paths
    ADD CONSTRAINT matrix_arc_paths_check1 CHECK (((distance_km > (0)::numeric) AND (travel_minutes > (0)::numeric)));
ALTER TABLE ONLY routing_private.matrix_arc_paths
    ADD CONSTRAINT matrix_arc_paths_edge_ids_check CHECK (((cardinality(edge_ids) >= 1) AND (cardinality(edge_ids) <= 20000)));
ALTER TABLE ONLY routing_private.matrix_arc_paths
    ADD CONSTRAINT matrix_arc_paths_matrix_id_fkey FOREIGN KEY (matrix_id) REFERENCES routing_private.matrices(matrix_id) ON DELETE CASCADE;

-- Functions (final deployed definitions)
CREATE OR REPLACE FUNCTION handover_private.guard_acknowledgement()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE keep text[] := ARRAY['ngo_user_id','ngo_collected','ngo_note','ngo_request_id','ngo_responded_at'];
BEGIN
  IF TG_OP IN ('DELETE','TRUNCATE') THEN RAISE EXCEPTION 'HANDOVER_ACK_IMMUTABLE'; END IF;
  IF (to_jsonb(OLD) - keep) IS DISTINCT FROM (to_jsonb(NEW) - keep)
     OR OLD.ngo_request_id IS NOT NULL OR NEW.ngo_request_id IS NULL THEN
    RAISE EXCEPTION 'HANDOVER_ACK_IMMUTABLE';
  END IF;
  RETURN NEW;
END $function$;

CREATE OR REPLACE FUNCTION handover_private.myt(p_at timestamp with time zone)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  SELECT to_char(p_at AT TIME ZONE 'Asia/Kuala_Lumpur', 'DD Mon HH24:MI')
$function$;

CREATE OR REPLACE FUNCTION handover_private.reason_label(p_reason text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  SELECT CASE p_reason WHEN 'NGO_DID_NOT_ARRIVE' THEN 'NGO did not arrive'
    WHEN 'ITEMS_STILL_HERE' THEN 'items are still here'
    WHEN 'PARTIAL_HANDOVER' THEN 'only part was handed over'
    WHEN 'OTHER' THEN 'other reason' END
$function$;

CREATE OR REPLACE FUNCTION handover_private.subjects()
 RETURNS TABLE(claim_id uuid, listing_id uuid, source_type text, donation_id uuid, batch_id uuid, hub_id uuid, ngo_user_id uuid, ngo_name text, counterpart_user_id uuid, counterpart_role text, subject_title text, reference text, completed_at timestamp with time zone, deadline timestamp with time zone, status text, dispute_state text, handed_over boolean, reason text, acknowledged_at timestamp with time zone, response_deadline timestamp with time zone, ngo_collected boolean, ngo_note text, ngo_responded_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  SELECT c.claim_id, c.listing_id, l.source_type, l.donation_id, l.batch_id, b.hub_id,
    c.ngo_user_id, coalesce(n.ngo_name, 'The NGO'),
    CASE l.source_type WHEN 'DIRECT_DONATION' THEN d.donor_user_id ELSE h.admin_user_id END,
    CASE l.source_type WHEN 'DIRECT_DONATION' THEN 'DONOR' ELSE 'HUB_ADMIN' END,
    CASE l.source_type WHEN 'DIRECT_DONATION' THEN coalesce(d.title, 'Donation')
      ELSE coalesce(cat.category_name || ' batch', 'Hub batch') END,
    CASE l.source_type WHEN 'DIRECT_DONATION'
      THEN 'DN-' || upper(left(replace(l.donation_id::text, '-', ''), 8))
      ELSE 'HB-' || upper(left(replace(l.batch_id::text, '-', ''), 8)) END,
    c.closed_at, c.closed_at + cfg.ack_window,
    CASE WHEN a.claim_id IS NOT NULL AND a.handed_over THEN 'CONFIRMED'
      WHEN a.claim_id IS NOT NULL THEN 'DISPUTED'
      WHEN c.close_reason = 'RECONCILED_HANDOVER_CONFIRMED' THEN 'RECONCILED_CONFIRMED'
      WHEN NOT req.requested THEN 'NOT_REQUESTED'
      WHEN statement_timestamp() < c.closed_at + cfg.ack_window THEN 'AWAITING_CONFIRMATION'
      ELSE 'UNACKNOWLEDGED' END,
    CASE WHEN a.claim_id IS NULL OR a.handed_over THEN NULL
      WHEN a.ngo_collected THEN 'NGO_MAINTAINS'
      WHEN a.ngo_collected = false THEN 'NGO_WITHDREW'
      WHEN statement_timestamp() < a.submitted_at + cfg.response_window THEN 'AWAITING_NGO'
      ELSE 'NGO_NO_RESPONSE' END,
    a.handed_over, a.reason, a.submitted_at,
    CASE WHEN a.claim_id IS NOT NULL AND NOT a.handed_over THEN a.submitted_at + cfg.response_window END,
    a.ngo_collected, a.ngo_note, a.ngo_responded_at
  FROM public.donation_claims c
  JOIN public.listings l ON l.listing_id = c.listing_id
  CROSS JOIN handover_private.config cfg
  LEFT JOIN public.donations d ON d.donation_id = l.donation_id
  LEFT JOIN public.hub_batches b ON b.batch_id = l.batch_id
  LEFT JOIN public.community_hubs h ON h.hub_id = b.hub_id
  LEFT JOIN public.donation_categories cat ON cat.category_id = b.batch_category_id
  LEFT JOIN public.ngo_profiles n ON n.user_id = c.ngo_user_id
  LEFT JOIN public.handover_acknowledgements a ON a.claim_id = c.claim_id
  CROSS JOIN LATERAL (
    SELECT c.close_reason IS NULL AND c.closed_at IS NOT NULL AND c.closed_at >= cfg.activated_at
      AND EXISTS (SELECT 1 FROM public.audit_events e WHERE e.claim_id = c.claim_id
                  AND e.event_type = 'COMPLETE_PICKUP' AND e.outcome = 'SUCCESS') AS requested
  ) req
  WHERE c.claim_status = 'COMPLETED'
$function$;

CREATE OR REPLACE FUNCTION public.acknowledge_my_handover(p_claim uuid, p_handed_over boolean, p_reason text, p_request uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  uid uuid := auth.uid();
  actor text := 'user:' || auth.uid();
  payload jsonb := jsonb_build_object('claim', p_claim, 'handed_over', p_handed_over, 'reason', p_reason);
  prior jsonb; result jsonb; s record; v_at timestamptz;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF p_claim IS NULL OR p_handed_over IS NULL OR p_request IS NULL THEN
    RAISE EXCEPTION 'CLAIM_ANSWER_AND_REQUEST_REQUIRED';
  END IF;
  prior := resolution_private.receipt(actor, p_request, 'HANDOVER_ACKNOWLEDGEMENT', payload);
  IF prior IS NOT NULL THEN RETURN prior; END IF;
  IF (p_handed_over AND p_reason IS NOT NULL) OR (NOT p_handed_over AND (p_reason IS NULL OR
      p_reason NOT IN ('NGO_DID_NOT_ARRIVE','ITEMS_STILL_HERE','PARTIAL_HANDOVER','OTHER'))) THEN
    RAISE EXCEPTION 'HANDOVER_ACK_REASON_INVALID';
  END IF;
  -- Serialises statements for this claim only. No claim, lease, custody or route row is
  -- locked or written, so route operations are never blocked.
  PERFORM pg_advisory_xact_lock(hashtextextended('handover-ack:' || p_claim::text, 0));
  SELECT * INTO s FROM handover_private.subjects() x WHERE x.claim_id = p_claim;
  IF s.claim_id IS NULL OR s.counterpart_user_id IS DISTINCT FROM uid OR NOT EXISTS (
       SELECT 1 FROM public.user_profiles u WHERE u.user_id = uid AND u.role = s.counterpart_role) THEN
    RAISE EXCEPTION 'HANDOVER_ACK_FORBIDDEN';
  END IF;
  IF s.status IN ('CONFIRMED','DISPUTED') THEN RAISE EXCEPTION 'HANDOVER_ACK_ALREADY_RECORDED'; END IF;
  IF s.status IN ('NOT_REQUESTED','RECONCILED_CONFIRMED') THEN RAISE EXCEPTION 'HANDOVER_ACK_NOT_REQUESTED'; END IF;
  IF s.status <> 'AWAITING_CONFIRMATION' OR clock_timestamp() >= s.deadline THEN
    RAISE EXCEPTION 'HANDOVER_ACK_WINDOW_CLOSED';
  END IF;

  INSERT INTO public.handover_acknowledgements(claim_id, listing_id, source_type, donation_id, batch_id, hub_id,
    actor_user_id, actor_role, handed_over, reason, request_id)
  VALUES (p_claim, s.listing_id, s.source_type, s.donation_id, s.batch_id,
    CASE WHEN s.source_type = 'HUB_BATCH' THEN s.hub_id END,
    uid, s.counterpart_role, p_handed_over, p_reason, p_request)
  RETURNING submitted_at INTO v_at;
  INSERT INTO public.audit_events(actor_user_id, actor_role, entity_type, entity_id, event_type, request_id,
    claim_id, reason_code, outcome, details)
  VALUES (uid, s.counterpart_role, 'CLAIM', p_claim,
    CASE WHEN p_handed_over THEN 'HANDOVER_ACKNOWLEDGED' ELSE 'HANDOVER_DISPUTED' END,
    p_request, p_claim, p_reason, 'SUCCESS',
    jsonb_build_object('handed_over', p_handed_over, 'source_type', s.source_type,
      'donation_id', s.donation_id, 'batch_id', s.batch_id, 'reference', s.reference,
      'completed_at', s.completed_at, 'deadline', s.deadline, 'custody_changed', false));
  result := jsonb_build_object('contract', 'geolock.handover-acknowledgement.v1',
    'outcome', CASE WHEN p_handed_over THEN 'CONFIRMED' ELSE 'DISPUTED' END,
    'claim_id', p_claim, 'reference', s.reference, 'handed_over', p_handed_over, 'reason', p_reason,
    'acknowledged_at', v_at, 'custody_changed', false);
  RETURN resolution_private.save_receipt(actor, p_request, 'HANDOVER_ACKNOWLEDGEMENT', payload, result);
END $function$;

CREATE OR REPLACE FUNCTION public.get_my_candidate_geometry(p_candidate uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  ngo uuid := auth.uid();
  c routing_private.candidates%rowtype; s routing_private.snapshots%rowtype;
  stored boolean; routes jsonb := '[]'; legs jsonb; all_legs jsonb := '[]'; route jsonb; stop jsonb;
  seq integer; node text; node_task uuid; node_visible boolean; vis boolean; task uuid;
BEGIN
  IF ngo IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.ngo_profiles n WHERE n.user_id = ngo AND n.active_flag) THEN
    RAISE EXCEPTION 'ACTIVE_NGO_ONLY';
  END IF;
  SELECT * INTO c FROM routing_private.candidates WHERE candidate_id = p_candidate;
  IF FOUND THEN SELECT * INTO s FROM routing_private.snapshots WHERE snapshot_id = c.snapshot_id; END IF;
  IF c.candidate_id IS NULL OR s.ngo_id IS DISTINCT FROM ngo THEN RAISE EXCEPTION 'CANDIDATE_NOT_FOUND'; END IF;
  stored := s.matrix_id IS NOT NULL AND EXISTS (SELECT 1 FROM routing_private.matrix_arc_paths WHERE matrix_id = s.matrix_id);
  FOR route IN SELECT value FROM jsonb_array_elements(coalesce(c.body->'plan'->'routes', '[]')) LOOP
    legs := '[]'; seq := 0;
    node := route->>'start_node_id'; node_task := NULL; node_visible := true;
    FOR stop IN SELECT value FROM jsonb_array_elements(coalesce(route->'stops', '[]')) LOOP
      task := (stop->>'task_id')::uuid;
      vis := EXISTS (SELECT 1 FROM public.pickup_tasks t
                      WHERE t.task_id = task AND t.ngo_user_id = ngo AND routing_private.coord_location_allowed(t.claim_id));
      seq := seq + 1;
      legs := legs || routing_private.geometry_leg(s.matrix_id, node, stop->>'road_node_id', node_visible AND vis, 'PLANNED', seq, node_task, task);
      node := stop->>'road_node_id'; node_task := task; node_visible := vis;
    END LOOP;
    seq := seq + 1;
    legs := legs || routing_private.geometry_leg(s.matrix_id, node, route->>'end_node_id', node_visible, 'RETURN', seq, node_task, NULL);
    routes := routes || jsonb_build_array(jsonb_build_object('vehicle_id', route->>'vehicle_id',
      'start_node_id', route->>'start_node_id', 'end_node_id', route->>'end_node_id',
      'geometry_status', routing_private.geometry_status(legs, stored), 'legs', legs));
    all_legs := all_legs || legs;
  END LOOP;
  RETURN jsonb_build_object('contract', 'geolock.candidate-geometry.v1', 'ngo_id', ngo, 'candidate_id', p_candidate,
    'snapshot_id', s.snapshot_id, 'server_now', clock_timestamp(),
    'geometry_status', routing_private.geometry_status(all_legs, stored), 'routes', routes);
END
$function$;

CREATE OR REPLACE FUNCTION public.get_my_claim_references()
 RETURNS TABLE(claim_id uuid, listing_id uuid, source_type text, donation_id uuid, batch_id uuid)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
begin
  if auth.uid() is null or not exists(select 1 from public.ngo_profiles n
    where n.user_id=auth.uid() and n.active_flag) then
    raise exception 'ACTIVE_NGO_ONLY';
  end if;
  return query
  select c.claim_id, c.listing_id, l.source_type::text,
         case when l.source_type='DIRECT_DONATION' then l.donation_id end,
         case when l.source_type='HUB_BATCH' then l.batch_id end
    from public.donation_claims c
    join public.listings l on l.listing_id=c.listing_id
   where c.ngo_user_id=auth.uid()
   order by c.claimed_at desc, c.claim_id;
end
$function$;

CREATE OR REPLACE FUNCTION public.get_my_current_pickup_contact(p_route uuid, p_task uuid)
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

CREATE OR REPLACE FUNCTION public.get_my_handover_acknowledgements(p_role text, p_hub uuid DEFAULT NULL::uuid, p_subject uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE uid uuid := auth.uid();
BEGIN
  IF uid IS NULL OR p_role IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_profiles u WHERE u.user_id = uid AND u.role = p_role
  ) OR NOT (CASE p_role
    WHEN 'DONOR' THEN p_hub IS NULL
    WHEN 'NGO' THEN p_hub IS NULL AND EXISTS (
      SELECT 1 FROM public.ngo_profiles n WHERE n.user_id = uid AND n.active_flag)
    WHEN 'HUB_ADMIN' THEN EXISTS (
      SELECT 1 FROM public.community_hubs h WHERE h.hub_id = p_hub AND h.admin_user_id = uid)
    ELSE false END)
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'HANDOVER_ACK_SCOPE_FORBIDDEN';
  END IF;
  RETURN jsonb_build_object('contract', 'geolock.handover-acknowledgements.v1', 'rows', coalesce((
    SELECT jsonb_agg(jsonb_build_object(
      'claim_id', s.claim_id, 'source_type', s.source_type, 'donation_id', s.donation_id,
      'batch_id', s.batch_id, 'reference', s.reference, 'title', s.subject_title,
      'ngo_name', s.ngo_name, 'counterpart_role', s.counterpart_role,
      'completed_at', s.completed_at, 'deadline', s.deadline, 'status', s.status,
      'dispute_state', s.dispute_state, 'handed_over', s.handed_over, 'reason', s.reason,
      'acknowledged_at', s.acknowledged_at, 'response_deadline', s.response_deadline,
      'ngo_collected', s.ngo_collected, 'ngo_note', s.ngo_note, 'ngo_responded_at', s.ngo_responded_at,
      'can_acknowledge', p_role <> 'NGO' AND s.status = 'AWAITING_CONFIRMATION',
      'can_respond', p_role = 'NGO' AND s.dispute_state = 'AWAITING_NGO')
      ORDER BY s.completed_at DESC, s.claim_id)
    FROM (SELECT * FROM handover_private.subjects() x
          WHERE CASE p_role
            WHEN 'DONOR' THEN x.counterpart_role = 'DONOR' AND x.counterpart_user_id = uid
            WHEN 'NGO' THEN x.ngo_user_id = uid
            ELSE x.counterpart_role = 'HUB_ADMIN' AND x.hub_id = p_hub AND x.counterpart_user_id = uid END
            AND (p_subject IS NULL OR p_subject IN (x.claim_id, x.donation_id, x.batch_id))
            AND (p_subject IS NOT NULL OR x.status <> 'NOT_REQUESTED')
          ORDER BY x.completed_at DESC, x.claim_id LIMIT 100) s), '[]'::jsonb));
END $function$;

CREATE OR REPLACE FUNCTION public.get_my_historical_planning_recovery(p_request uuid, p_snapshot uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
AS $function$
DECLARE
 ngo uuid := auth.uid();
 s routing_private.snapshots%rowtype;
 horizon_end timestamptz;
 checked_at timestamptz;
 automatic_request uuid;
 evidence record;
 evidence_body jsonb := '{}'::jsonb;
 status text;
BEGIN
 IF ngo IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
 IF NOT EXISTS (
  SELECT FROM public.ngo_profiles n JOIN public.user_profiles u ON u.user_id = n.user_id AND u.role = n.role
  WHERE n.user_id = ngo AND n.active_flag AND n.role = 'NGO'
 ) THEN RAISE EXCEPTION 'ACTIVE_NGO_PROFILE_REQUIRED'; END IF;

 SELECT * INTO s FROM routing_private.snapshots
 WHERE snapshot_id = p_snapshot AND request_id = p_request AND ngo_id = ngo;
 IF NOT FOUND THEN RAISE EXCEPTION 'HISTORICAL_PLANNING_UNAVAILABLE'; END IF;

 -- A busy writer is an uncertain outcome. READ COMMITTED lets the evidence
 -- statement see commits made before the locks were acquired.
 horizon_end := routing_private.planning_horizon_end(s.cutoff, s.body);
 IF current_setting('transaction_isolation') <> 'read committed'
    OR NOT pg_try_advisory_xact_lock(hashtextextended('routing-snapshot-submission:' || p_snapshot::text, 0))
    OR NOT pg_try_advisory_xact_lock(hashtextextended('routing-ngo:' || ngo::text, 0)) THEN
  status := 'UNCONFIRMED';
 ELSE
  automatic_request := extensions.uuid_generate_v5(p_snapshot, 'geolock-worker-v1:authorize-auto-now');
  WITH candidates AS MATERIALIZED (
   SELECT c.candidate_id, c.digest FROM routing_private.candidates c WHERE c.snapshot_id = p_snapshot
  ), routes AS MATERIALIZED (
   SELECT b.route_id FROM routing_private.bindings b
   WHERE b.ngo_id = ngo AND b.candidate_id IN (SELECT candidate_id FROM candidates)
   UNION
   SELECT r.route_id FROM public.pickup_routes r WHERE r.ngo_user_id = ngo
     AND (r.matrix_id = s.matrix_id::text
          OR r.validation_reference IN (SELECT candidate_id::text FROM candidates))
  ), owner_receipts AS MATERIALIZED (
   SELECT r.request_id, r.result FROM routing_private.requests r
   WHERE r.ngo_id = ngo AND r.operation IN ('AUTHORIZE', 'AUTHORIZE_START')
  ), matched_receipts AS MATERIALIZED (
   SELECT r.* FROM owner_receipts r
   WHERE r.request_id IN (p_request, automatic_request)
      OR r.result->>'snapshot_id' = p_snapshot::text
      OR r.result->>'candidate_id' IN (SELECT candidate_id::text FROM candidates)
      OR r.result->>'route_id' IN (SELECT route_id::text FROM routes)
      OR (r.result->'route_ids') ?| ARRAY(SELECT route_id::text FROM routes)
      OR r.result->>'authorization_request_id' = automatic_request::text
  )
  SELECT
   ARRAY(SELECT candidate_id FROM candidates ORDER BY candidate_id) AS candidate_ids,
   ARRAY(SELECT c.candidate_id FROM candidates c WHERE EXISTS (
          SELECT FROM routing_private.validations v
          WHERE v.candidate_id = c.candidate_id AND v.candidate_digest = c.digest
        ) ORDER BY c.candidate_id) AS attested_candidate_ids,
   -- Stricter than attested: ANY validation row for any candidate, whatever its digest.
   EXISTS(SELECT FROM routing_private.validations v
          WHERE v.candidate_id IN (SELECT candidate_id FROM candidates)) AS any_validation,
   ARRAY(SELECT route_id FROM routes ORDER BY route_id) AS route_ids,
   ARRAY(SELECT r.request_id FROM owner_receipts r
         WHERE r.request_id IN (SELECT request_id FROM matched_receipts)
            OR r.request_id::text IN (SELECT result->>'authorization_request_id' FROM matched_receipts)
            OR r.result->>'authorization_request_id' IN (SELECT request_id::text FROM matched_receipts)
         ORDER BY r.request_id) AS receipt_request_ids,
   EXISTS(SELECT FROM owner_receipts r
          WHERE NOT EXISTS (
           SELECT FROM routing_private.snapshots other
           WHERE other.ngo_id = ngo AND other.snapshot_id <> p_snapshot
             AND (other.snapshot_id::text = r.result->>'snapshot_id'
                  OR EXISTS (SELECT FROM routing_private.candidates c
                    WHERE c.snapshot_id = other.snapshot_id
                      AND c.candidate_id::text = r.result->>'candidate_id'))
          )
         ) AS has_unresolved_receipt,
   EXISTS(SELECT FROM pg_trigger t
          WHERE t.tgrelid = 'routing_private.candidates'::regclass
            AND t.tgname = 'fence_expired_routing_candidate'
            AND t.tgfoid = 'routing_private.fence_expired_routing_candidate()'::regprocedure
            AND t.tgenabled = 'A') AS fence_enabled
  INTO evidence;

  checked_at := clock_timestamp();
  -- Terminal outcomes need: no route, no matched or unresolved receipt, the
  -- candidate fence enabled, a valid horizon and checked_at past it. Whether
  -- the snapshot was sealed no longer matters (P3-1): after horizon_end the
  -- fence refuses every candidate and the inner authorisation refuses every
  -- departure (p_depart_at > cutoff + horizon_minutes -> INVALID_DEPARTURE).
  status := CASE
   WHEN cardinality(evidence.route_ids) > 0 THEN 'COMMITTED_ROUTE'
   WHEN cardinality(evidence.receipt_request_ids) > 0 THEN 'UNCONFIRMED'
   WHEN evidence.has_unresolved_receipt OR NOT evidence.fence_enabled
     OR horizon_end IS NULL OR checked_at < horizon_end THEN
     CASE WHEN cardinality(evidence.candidate_ids) > 0 THEN 'CANDIDATE_EXISTS' ELSE 'UNCONFIRMED' END
   WHEN cardinality(evidence.candidate_ids) = 0 THEN 'EXPIRED_NO_COMMIT'
   -- P3-2: candidates exist but none was ever validated, and the horizon has
   -- strictly passed, so no departure can satisfy the inner authorisation.
   WHEN NOT evidence.any_validation AND cardinality(evidence.attested_candidate_ids) = 0
     AND checked_at > horizon_end THEN 'EXPIRED_UNATTESTED'
   ELSE 'CANDIDATE_EXISTS'
  END;
  evidence_body := jsonb_build_object(
   'candidate_ids', evidence.candidate_ids, 'attested_candidate_ids', evidence.attested_candidate_ids,
   'route_ids', evidence.route_ids, 'receipt_request_ids', evidence.receipt_request_ids
  );
 END IF;

 RETURN jsonb_build_object(
  'contract', 'geolock.historical-planning-recovery.v1', 'ngo_id', ngo,
  'request_id', p_request, 'snapshot_id', p_snapshot, 'outcome', status,
  'checked_at', coalesce(checked_at, clock_timestamp()), 'horizon_end', horizon_end
 ) || evidence_body;
END
$function$;

CREATE OR REPLACE FUNCTION public.get_my_notification_feed(p_role text, p_hub uuid DEFAULT NULL::uuid, p_limit integer DEFAULT 50, p_before_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_before_id text DEFAULT NULL::text)
 RETURNS TABLE(event_id text, event_type text, occurred_at timestamp with time zone, title text, message text, target_type text, target_id uuid, needs_action boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  actor uuid := auth.uid();
BEGIN
  IF actor IS NULL OR p_role IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_profiles u WHERE u.user_id = actor AND u.role = p_role
  ) OR NOT (CASE p_role
    WHEN 'DONOR' THEN p_hub IS NULL AND EXISTS (
      SELECT 1 FROM public.donor_profiles d WHERE d.user_id = actor)
    WHEN 'NGO' THEN p_hub IS NULL AND EXISTS (
      SELECT 1 FROM public.ngo_profiles n WHERE n.user_id = actor AND n.active_flag)
    WHEN 'HUB_ADMIN' THEN EXISTS (
      SELECT 1 FROM public.community_hubs h WHERE h.hub_id = p_hub AND h.admin_user_id = actor)
    ELSE false END)
  THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'NOTIFICATION_SCOPE_FORBIDDEN';
  END IF;
  IF (p_before_at IS NULL) <> (p_before_id IS NULL)
    OR (p_before_id IS NOT NULL AND (length(p_before_id) NOT BETWEEN 1 AND 160))
    OR (p_before_at IS NOT NULL AND NOT isfinite(p_before_at))
  THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'INVALID_NOTIFICATION_CURSOR';
  END IF;

  RETURN QUERY
  WITH donations AS MATERIALIZED (
    SELECT d.donation_id, d.created_at
    FROM public.donations d
    WHERE p_role = 'DONOR' AND d.donor_user_id = actor
  ), reservations AS MATERIALIZED (
    SELECT r.reservation_id, r.donation_id, r.hub_id, r.reserved_at,
      row_number() OVER (PARTITION BY r.donation_id
        ORDER BY r.reserved_at DESC, r.reservation_id DESC) = 1 AS latest
    FROM donations d JOIN public.hub_reservations r USING (donation_id)
  ), donor_listings AS (
    SELECT l.listing_id, d.donation_id, NULL::timestamptz AS added_at
    FROM donations d JOIN public.listings l ON l.donation_id = d.donation_id
    WHERE l.source_type = 'DIRECT_DONATION'
    UNION ALL
    SELECT l.listing_id, d.donation_id, m.added_at
    FROM donations d JOIN public.hub_batch_members m USING (donation_id)
    JOIN public.hub_batches b ON b.batch_id = m.batch_id AND b.hub_id = m.hub_id
    JOIN public.listings l ON l.batch_id = b.batch_id AND l.source_type = 'HUB_BATCH'
    WHERE m.membership_status = 'ACTIVE' AND b.published_at IS NOT NULL
  ), claims AS MATERIALIZED (
    SELECT c.*, l.source_type, l.donation_id AS direct_donation, l.batch_id,
      s.donation_id AS donor_target, source_actor.user_id AS counterpart,
      CASE WHEN l.source_type = 'DIRECT_DONATION'
        THEN coalesce(nullif(btrim(d.title), ''), 'the donation')
        WHEN cat.category_name IS NOT NULL THEN 'the ' || cat.category_name || ' batch'
        ELSE 'the batch' END AS subject_label,
      s.target_type, s.target_id
    FROM (
      SELECT c0.claim_id, dl.donation_id, 'donation'::text AS target_type, dl.donation_id AS target_id
      FROM donor_listings dl JOIN public.donation_claims c0 USING (listing_id)
      WHERE dl.added_at IS NULL OR dl.added_at <= c0.claimed_at
      UNION ALL
      SELECT c0.claim_id, NULL::uuid,
        CASE WHEN c0.claim_status <> 'ACTIVE' OR EXISTS (
          SELECT 1 FROM public.claim_leases le WHERE le.claim_id = c0.claim_id
          AND (le.lease_status = 'EXPIRED' OR
            (le.lease_status = 'ACTIVE' AND le.expires_at > statement_timestamp()))
        ) THEN 'claim' END, c0.claim_id
      FROM public.donation_claims c0
      WHERE p_role = 'NGO' AND c0.ngo_user_id = actor
      UNION ALL
      SELECT c0.claim_id, NULL::uuid, 'hubBatch', b.batch_id
      FROM public.hub_batches b JOIN public.listings l0 USING (batch_id)
      JOIN public.donation_claims c0 USING (listing_id)
      WHERE p_role = 'HUB_ADMIN' AND b.hub_id = p_hub AND l0.source_type = 'HUB_BATCH'
    ) s
    JOIN public.donation_claims c USING (claim_id)
    JOIN public.listings l ON l.listing_id = c.listing_id
    LEFT JOIN public.donations d ON d.donation_id = l.donation_id
    LEFT JOIN public.hub_batches b ON b.batch_id = l.batch_id
    LEFT JOIN public.donation_categories cat ON cat.category_id = b.batch_category_id
    LEFT JOIN public.community_hubs h ON h.hub_id = b.hub_id
    LEFT JOIN public.user_profiles source_actor ON
      (l.source_type = 'DIRECT_DONATION' AND source_actor.user_id = d.donor_user_id AND source_actor.role = 'DONOR')
      OR (l.source_type = 'HUB_BATCH' AND source_actor.user_id = h.admin_user_id AND source_actor.role = 'HUB_ADMIN')
  ), cases AS MATERIALIZED (
    SELECT rc.case_id, rc.claim_id, rc.opened_at, rc.resolved_at, rc.case_status,
      rc.evidence_round, rc.resolution_reason, c.claim_status, c.closed_at, c.close_reason,
      c.subject_label,
      rc.case_status = 'OPEN' AND rc.resolved_at IS NULL
        AND rc.review_requested_by IS NULL AND NOT EXISTS (
          SELECT 1 FROM public.claim_reconciliation_evidence e
          WHERE e.case_id = rc.case_id AND e.evidence_round = rc.evidence_round
            AND e.actor_user_id = actor
        ) AS awaiting_statement,
      CASE WHEN p_role = 'NGO' THEN c.counterpart ELSE ngo.user_id END AS counterpart,
      CASE p_role WHEN 'NGO' THEN 'ngoReconciliation'
        WHEN 'DONOR' THEN 'donorReconciliation' ELSE 'hubBatch' END AS dest,
      c.target_id AS dest_id
    FROM claims c JOIN public.claim_reconciliation_cases rc ON rc.claim_id = c.claim_id
      AND rc.listing_id = c.listing_id AND rc.source_type = c.source_type
      AND rc.donation_id IS NOT DISTINCT FROM c.direct_donation
    LEFT JOIN public.user_profiles ngo ON ngo.user_id = c.ngo_user_id AND ngo.role = 'NGO'
    WHERE p_role <> 'DONOR' OR c.source_type = 'DIRECT_DONATION'
  ), terminal_cases AS MATERIALIZED (
    SELECT c.*
    FROM cases c
    WHERE c.case_status IN ('RESOLVED_COLLECTED', 'RESOLVED_RELEASED')
      AND c.resolved_at BETWEEN c.opened_at AND statement_timestamp()
  ), reconciled_closures AS MATERIALIZED (
    -- The existing finalizers write these paired reasons on the same claim
    -- and case. Use their ordering as a consistency check, not a time match.
    SELECT c.claim_id
    FROM terminal_cases c
    WHERE c.closed_at BETWEEN c.opened_at AND c.resolved_at
      AND (
        (c.case_status = 'RESOLVED_COLLECTED' AND c.claim_status = 'COMPLETED'
          AND c.resolution_reason = 'BOTH_PARTIES_CONFIRMED_HANDOVER'
          AND c.close_reason = 'RECONCILED_HANDOVER_CONFIRMED')
        OR (c.case_status = 'RESOLVED_RELEASED' AND c.claim_status = 'RELEASED'
          AND (
            (c.resolution_reason = 'BOTH_PARTIES_CONFIRMED_NO_HANDOVER'
              AND c.close_reason IN ('RECONCILED_NO_HANDOVER', 'RECONCILED_STARTED_NO_HANDOVER'))
            OR (c.resolution_reason = 'ROUTE_INTERRUPTED_NO_HANDOVER'
              AND c.close_reason = 'ROUTE_INTERRUPTED_NO_HANDOVER')
          ))
      )
    GROUP BY c.claim_id
    HAVING count(*) = 1
  ), owned_routes AS MATERIALIZED (
    SELECT r.route_id, r.route_status, r.authorised_at, b.started_at, b.closed_at
    FROM public.pickup_routes r JOIN routing_private.bindings b USING (route_id)
    WHERE p_role = 'NGO' AND r.ngo_user_id = actor AND b.ngo_id = actor
      AND r.authorised_at IS NOT NULL AND r.route_status IN
        ('AUTHORISED','IN_PROGRESS','COMPLETED','CANCELLED','STALE','ABANDONED')
  ), acks AS MATERIALIZED (
    SELECT x.*, p_role = 'NGO' AS ngo_view,
      CASE x.counterpart_role WHEN 'DONOR' THEN 'donor' ELSE 'hub admin' END AS who
    FROM handover_private.subjects() x
    WHERE (p_role = 'NGO' AND x.ngo_user_id = actor)
       OR (p_role = 'DONOR' AND x.counterpart_role = 'DONOR' AND x.counterpart_user_id = actor)
  ), events AS (
    SELECT 'submitted:' || d.donation_id AS id, 'DONATION_SUBMITTED' AS kind,
      d.created_at AS at, 'Donation submitted' AS heading, 'Your donation was submitted.' AS body,
      'donation' AS dest, d.donation_id AS dest_id, false AS action
    FROM donations d
    UNION ALL
    SELECT 'booked:' || r.reservation_id, 'DROP_OFF_BOOKED', r.reserved_at,
      'Hub drop-off booked', 'A drop-off was booked for your donation.',
      CASE WHEN r.latest THEN 'dropOffPass' ELSE 'donation' END, r.donation_id, false
    FROM reservations r
    UNION ALL
    SELECT 'received:' || h.receipt_id, 'DONATION_RECEIVED', h.received_at,
      'Donation received at Hub', 'The Hub recorded receipt of your donation.',
      CASE WHEN r.latest THEN 'dropOffPass' ELSE 'donation' END, r.donation_id, false
    FROM reservations r JOIN public.hub_receipts h USING (reservation_id, donation_id, hub_id)
    UNION ALL
    SELECT x.prefix || c.claim_id || coalesce(':' || c.donor_target::text, ''), x.kind, x.at,
      x.heading, x.body, c.target_type, c.target_id, false
    FROM claims c
    CROSS JOIN LATERAL (VALUES
      ('claimed:', CASE p_role WHEN 'DONOR' THEN 'DONATION_CLAIMED' ELSE 'CLAIM_CONFIRMED' END,
        c.claimed_at, CASE p_role WHEN 'DONOR' THEN 'Donation claimed' ELSE 'Claim confirmed' END,
        CASE p_role WHEN 'DONOR' THEN 'An NGO claimed your donation.' ELSE 'Your pickup claim was confirmed.' END),
      ('collected:', CASE p_role WHEN 'DONOR' THEN 'DONATION_COLLECTED' ELSE 'PICKUP_COLLECTED' END,
        CASE WHEN c.claim_status = 'COMPLETED' THEN c.closed_at END,
        CASE p_role WHEN 'DONOR' THEN 'Donation collected' ELSE 'Pickup collected' END,
        CASE p_role WHEN 'DONOR' THEN 'The NGO reported collecting your donation.'
          ELSE 'You recorded this pickup as collected.' END),
      ('expired:', 'CLAIM_EXPIRED',
        CASE WHEN c.claim_status = 'EXPIRED' OR
          (c.claim_status = 'RELEASED' AND c.close_reason = 'EXPIRED_SAFE_RELEASE') THEN c.closed_at END,
        'Claim expired', 'The pickup claim was closed because it expired.'),
      ('released:', 'CLAIM_RELEASED',
        CASE WHEN c.claim_status = 'RELEASED' AND c.close_reason IS DISTINCT FROM 'EXPIRED_SAFE_RELEASE'
          THEN c.closed_at END, 'Claim released', 'The pickup claim was released.')
    ) x(prefix, kind, at, heading, body)
    WHERE p_role IN ('DONOR', 'NGO') AND x.at IS NOT NULL
      AND (x.prefix NOT IN ('released:', 'collected:') OR NOT EXISTS (
        SELECT 1 FROM reconciled_closures r WHERE r.claim_id = c.claim_id
      ))
    UNION ALL
    SELECT 'pickup-started:' || c.claim_id, 'PICKUP_STARTED', s.at, 'Pickup started',
      'The start of your pickup was recorded.',
      CASE WHEN managed.route_id IS NOT NULL THEN 'route' ELSE c.target_type END,
      coalesce(managed.route_id, c.target_id), false
    FROM claims c
    LEFT JOIN LATERAL (
      SELECT r.route_id, i.consumed_at
      FROM public.pickup_tasks t JOIN routing_private.items i USING (task_id)
      JOIN owned_routes r USING (route_id)
      WHERE t.claim_id = c.claim_id AND t.listing_id = c.listing_id
        AND t.ngo_user_id = actor AND i.consumed_at IS NOT NULL
      ORDER BY i.consumed_at, r.route_id
      LIMIT 1
    ) managed ON true
    CROSS JOIN LATERAL (
      SELECT least(
        (SELECT min(a.occurred_at) FROM public.audit_events a
         WHERE a.entity_type = 'CLAIM' AND a.entity_id = c.claim_id
           AND a.event_type = 'START_PICKUP' AND a.outcome = 'SUCCESS'),
        managed.consumed_at
      ) AS at
    ) s
    WHERE p_role = 'NGO' AND s.at IS NOT NULL
    UNION ALL
    SELECT x.prefix || r.route_id, x.kind, x.at, x.heading, x.body, 'route', r.route_id, false
    FROM owned_routes r
    CROSS JOIN LATERAL (VALUES
      ('route-authorized:', 'ROUTE_AUTHORIZED', r.authorised_at, 'Route authorized', 'Your pickup route was authorized.'),
      ('route-started:', 'ROUTE_STARTED', r.started_at, 'Route started', 'Your pickup route started.'),
      ('route-closed:', CASE WHEN r.route_status = 'COMPLETED' THEN 'ROUTE_COMPLETED' ELSE 'ROUTE_CLOSED' END,
        CASE WHEN r.route_status IN ('COMPLETED','CANCELLED','STALE','ABANDONED') THEN r.closed_at END,
        CASE WHEN r.route_status = 'COMPLETED' THEN 'Route completed' ELSE 'Route closed' END,
        'Your pickup route was closed.')
    ) x(prefix, kind, at, heading, body)
    WHERE x.at IS NOT NULL
    UNION ALL
    SELECT 'review:' || c.case_id, 'HANDOVER_REVIEW', c.opened_at, 'Handover review opened',
      CASE WHEN c.awaiting_statement THEN 'Review the handover details.' ELSE 'A handover review was opened.' END,
      c.dest, c.dest_id, c.awaiting_statement
    FROM cases c WHERE p_role <> 'HUB_ADMIN'
    UNION ALL
    SELECT 'statement:' || c.case_id || ':' || e.evidence_round, 'HANDOVER_STATEMENT_RECEIVED', min(e.submitted_at),
      'Handover statement received', 'The other party submitted a handover statement.', c.dest, c.dest_id, false
    FROM cases c JOIN public.claim_reconciliation_evidence e ON e.case_id = c.case_id
      AND e.actor_user_id = c.counterpart AND e.actor_user_id <> actor
    WHERE e.submitted_at >= c.opened_at AND (c.resolved_at IS NULL OR e.submitted_at <= c.resolved_at)
      AND NOT EXISTS (
        SELECT 1 FROM terminal_cases t WHERE t.case_id = c.case_id
          AND t.evidence_round = e.evidence_round
      )
    GROUP BY c.case_id, e.evidence_round, c.dest, c.dest_id
    UNION ALL
    SELECT 'resolved:' || c.case_id, 'HANDOVER_RESOLVED', c.resolved_at,
      CASE WHEN c.case_status = 'RESOLVED_COLLECTED'
        THEN 'Handover resolved — collected' ELSE 'Handover resolved — not collected' END,
      'The handover review for ' || c.subject_label ||
        CASE WHEN c.case_status = 'RESOLVED_COLLECTED' THEN ' confirmed collection.'
          ELSE ' was resolved without collection.' END,
      c.dest, c.dest_id, false
    FROM terminal_cases c
    UNION ALL
    SELECT 'handover-request:' || k.claim_id, 'HANDOVER_CONFIRMATION_REQUESTED', k.completed_at,
      'Confirm handover',
      format('%s reported collecting %s. Please confirm by %s.', k.ngo_name, k.reference,
        handover_private.myt(k.deadline)),
      'donation', k.donation_id, k.status = 'AWAITING_CONFIRMATION'
    FROM acks k WHERE NOT k.ngo_view AND k.status IN ('AWAITING_CONFIRMATION','CONFIRMED','DISPUTED','UNACKNOWLEDGED')
    UNION ALL
    SELECT 'handover-answer:' || k.claim_id,
      CASE WHEN k.handed_over THEN 'HANDOVER_CONFIRMED' ELSE 'HANDOVER_DISPUTED' END, k.acknowledged_at,
      CASE WHEN k.handed_over THEN 'Handover confirmed' ELSE 'Handover disputed' END,
      CASE WHEN k.handed_over
        THEN format('The %s confirmed the handover of %s.', k.who, k.reference)
        ELSE format('The %s says %s was not handed over (%s). Respond by %s.', k.who, k.reference,
          handover_private.reason_label(k.reason), handover_private.myt(k.response_deadline)) END,
      'claim', k.claim_id, k.dispute_state IS NOT DISTINCT FROM 'AWAITING_NGO'
    FROM acks k WHERE k.ngo_view AND k.acknowledged_at IS NOT NULL
    UNION ALL
    SELECT 'handover-response:' || k.claim_id, 'HANDOVER_DISPUTE_RESPONSE', k.ngo_responded_at,
      'NGO responded to your dispute',
      CASE WHEN k.ngo_collected
        THEN format('%s states it collected %s. Both statements stay on record.', k.ngo_name, k.reference)
        ELSE format('%s confirmed it did not collect %s.', k.ngo_name, k.reference) END,
      'donation', k.donation_id, false
    FROM acks k WHERE NOT k.ngo_view AND k.ngo_responded_at IS NOT NULL
    UNION ALL
    SELECT 'handover-unacknowledged:' || k.claim_id, 'HANDOVER_UNACKNOWLEDGED', k.deadline,
      'Handover not confirmed',
      format('No confirmation was recorded for %s within 24 hours.', k.reference),
      CASE WHEN k.ngo_view THEN 'claim' ELSE 'donation' END,
      CASE WHEN k.ngo_view THEN k.claim_id ELSE k.donation_id END, false
    FROM acks k WHERE k.status = 'UNACKNOWLEDGED'
    UNION ALL
    SELECT a.event_key, a.event_type, a.occurred_at, a.title, a.message,
      CASE WHEN a.donation_id IS NOT NULL THEN 'hubDonation'
        WHEN a.batch_id IS NOT NULL THEN 'hubBatch' END,
      coalesce(a.donation_id, a.batch_id), a.needs_action
    FROM unnest(CASE WHEN p_role = 'HUB_ADMIN' THEN ARRAY[p_hub] ELSE ARRAY[]::uuid[] END) hub(id)
    CROSS JOIN LATERAL public.get_my_hub_activity(hub.id, 200) a
    WHERE a.event_type NOT IN ('CLAIM_ENDED', 'BATCH_COLLECTED') OR NOT EXISTS (
      SELECT 1 FROM reconciled_closures r WHERE a.event_key = 'CLOSED:' || r.claim_id
    )
  )
  SELECT e.id, e.kind, e.at, e.heading, e.body, e.dest,
    CASE WHEN e.dest IS NOT NULL THEN e.dest_id END, e.action
  FROM events e
  WHERE e.at IS NOT NULL AND e.at <= statement_timestamp()
    AND (p_before_at IS NULL OR e.at < p_before_at
      OR (e.at = p_before_at AND e.id COLLATE "C" > p_before_id COLLATE "C"))
  ORDER BY e.at DESC, e.id COLLATE "C"
  LIMIT greatest(1, least(coalesce(p_limit, 50), 100));
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_my_route_geometry(p_route uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  ngo uuid := auth.uid();
  b routing_private.bindings%rowtype; r public.pickup_routes%rowtype; s routing_private.snapshots%rowtype;
  depot text; authorized boolean; stored boolean; base jsonb; legs jsonb := '[]'; seq integer := 0;
  node text; node_task uuid; node_visible boolean; vis boolean; x record; last_collected timestamptz;
BEGIN
  IF ngo IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.ngo_profiles n WHERE n.user_id = ngo AND n.active_flag) THEN
    RAISE EXCEPTION 'ACTIVE_NGO_ONLY';
  END IF;
  SELECT * INTO b FROM routing_private.bindings WHERE route_id = p_route AND ngo_id = ngo;
  IF NOT FOUND THEN RAISE EXCEPTION 'OWNED_MANAGED_ROUTE_NOT_FOUND'; END IF;
  SELECT * INTO STRICT r FROM public.pickup_routes WHERE route_id = p_route;
  -- Same authority as get_my_authorized_route.
  authorized := b.closed_at IS NULL AND r.ngo_user_id = ngo AND r.vehicle_id = b.vehicle_id
    AND r.validation_reference = b.candidate_id::text AND r.route_status IN ('AUTHORISED','IN_PROGRESS')
    AND EXISTS (SELECT 1 FROM routing_private.candidates c JOIN routing_private.validations v USING (candidate_id)
                  JOIN routing_private.snapshots sn USING (snapshot_id)
                 WHERE c.candidate_id = b.candidate_id AND v.candidate_digest = c.digest AND r.matrix_id = sn.matrix_id::text);
  SELECT sn.* INTO STRICT s FROM routing_private.candidates c JOIN routing_private.snapshots sn USING (snapshot_id)
   WHERE c.candidate_id = b.candidate_id;
  base := jsonb_build_object('contract', 'geolock.route-geometry.v1', 'ngo_id', ngo, 'route_id', p_route,
    'candidate_id', b.candidate_id, 'snapshot_id', s.snapshot_id, 'vehicle_id', b.vehicle_id, 'server_now', clock_timestamp());
  IF NOT authorized THEN
    RETURN base || jsonb_build_object('geometry_status', 'HIDDEN', 'legs', '[]'::jsonb);
  END IF;
  stored := EXISTS (SELECT 1 FROM routing_private.matrix_arc_paths WHERE matrix_id = s.matrix_id);
  SELECT v.depot_road_node_id INTO depot FROM public.vehicles v WHERE v.vehicle_id = b.vehicle_id;

  -- Travelled.
  node := depot; node_task := NULL; node_visible := true;
  FOR x IN SELECT i.task_id, t.pickup_road_node_id AS node, t.claim_id, t.ngo_user_id
             FROM routing_private.items i JOIN public.pickup_tasks t USING (task_id)
            WHERE i.route_id = p_route AND i.collected_at IS NOT NULL
            ORDER BY i.collected_at, i.ordinal LOOP
    vis := x.ngo_user_id = ngo AND routing_private.coord_location_allowed(x.claim_id);
    seq := seq + 1;
    legs := legs || routing_private.geometry_leg(s.matrix_id, node, x.node, node_visible AND vis, 'TRAVELLED', seq, node_task, x.task_id);
    node := x.node; node_task := x.task_id; node_visible := vis;
  END LOOP;
  SELECT max(collected_at) INTO last_collected FROM routing_private.items WHERE route_id = p_route;
  IF routing_private.coord_checkpoint(p_route) > coalesce(last_collected, '-infinity') THEN
    IF node_task IS NOT NULL THEN
      seq := seq + 1;
      legs := legs || routing_private.geometry_leg(s.matrix_id, node, depot, node_visible, 'TRAVELLED', seq, node_task, NULL);
    END IF;
    node := depot; node_task := NULL; node_visible := true;
  ELSE
    -- Remaining origin, as project_remaining: last collected stop by ordinal.
    SELECT i.task_id, t.pickup_road_node_id, t.ngo_user_id = ngo AND routing_private.coord_location_allowed(t.claim_id)
      INTO node_task, node, node_visible
      FROM routing_private.items i JOIN public.pickup_tasks t USING (task_id)
     WHERE i.route_id = p_route AND i.collected_at IS NOT NULL ORDER BY i.ordinal DESC LIMIT 1;
    IF NOT FOUND THEN node := depot; node_task := NULL; node_visible := true; END IF;
  END IF;

  -- Remaining.
  FOR x IN SELECT i.task_id, t.pickup_road_node_id AS node, t.claim_id, t.ngo_user_id
             FROM routing_private.items i JOIN public.pickup_tasks t USING (task_id)
            WHERE i.route_id = p_route AND i.released_at IS NULL AND i.collected_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM routing_private.deferred_stops d
                               WHERE d.route_id = i.route_id AND d.task_id = i.task_id AND d.status = 'DEFERRED')
            ORDER BY i.ordinal LOOP
    vis := x.ngo_user_id = ngo AND routing_private.coord_location_allowed(x.claim_id);
    seq := seq + 1;
    legs := legs || routing_private.geometry_leg(s.matrix_id, node, x.node, node_visible AND vis, 'REMAINING', seq, node_task, x.task_id);
    node := x.node; node_task := x.task_id; node_visible := vis;
  END LOOP;
  IF node_task IS NOT NULL THEN
    seq := seq + 1;
    legs := legs || routing_private.geometry_leg(s.matrix_id, node, depot, node_visible, 'RETURN', seq, node_task, NULL);
  END IF;

  RETURN base || jsonb_build_object('geometry_status', routing_private.geometry_status(legs, stored),
    'depot_road_node_id', depot, 'legs', legs);
END
$function$;

CREATE OR REPLACE FUNCTION public.report_my_unsuccessful_pickup(p_claim uuid, p_reason text, p_request uuid)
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

CREATE OR REPLACE FUNCTION public.respond_to_my_handover_dispute(p_claim uuid, p_collected boolean, p_note text, p_request uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  uid uuid := auth.uid();
  actor text := 'user:' || auth.uid();
  note text := nullif(btrim(p_note), '');
  payload jsonb := jsonb_build_object('claim', p_claim, 'collected', p_collected, 'note', nullif(btrim(p_note), ''));
  prior jsonb; result jsonb; s record; v_at timestamptz := clock_timestamp();
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'UNAUTHENTICATED'; END IF;
  IF p_claim IS NULL OR p_collected IS NULL OR p_request IS NULL THEN
    RAISE EXCEPTION 'CLAIM_ANSWER_AND_REQUEST_REQUIRED';
  END IF;
  prior := resolution_private.receipt(actor, p_request, 'HANDOVER_DISPUTE_RESPONSE', payload);
  IF prior IS NOT NULL THEN RETURN prior; END IF;
  IF char_length(note) > 280 THEN RAISE EXCEPTION 'HANDOVER_NOTE_TOO_LONG'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('handover-ack:' || p_claim::text, 0));
  SELECT * INTO s FROM handover_private.subjects() x WHERE x.claim_id = p_claim;
  IF s.claim_id IS NULL OR s.ngo_user_id IS DISTINCT FROM uid OR NOT EXISTS (
       SELECT 1 FROM public.user_profiles u WHERE u.user_id = uid AND u.role = 'NGO') THEN
    RAISE EXCEPTION 'HANDOVER_DISPUTE_FORBIDDEN';
  END IF;
  IF s.status <> 'DISPUTED' THEN RAISE EXCEPTION 'HANDOVER_DISPUTE_NOT_FOUND'; END IF;
  IF s.dispute_state IN ('NGO_MAINTAINS','NGO_WITHDREW') THEN RAISE EXCEPTION 'HANDOVER_DISPUTE_ALREADY_ANSWERED'; END IF;
  IF s.dispute_state <> 'AWAITING_NGO' OR v_at >= s.response_deadline THEN
    RAISE EXCEPTION 'HANDOVER_DISPUTE_WINDOW_CLOSED';
  END IF;
  UPDATE public.handover_acknowledgements
     SET ngo_user_id = uid, ngo_collected = p_collected, ngo_note = note,
         ngo_request_id = p_request, ngo_responded_at = v_at
   WHERE handover_acknowledgements.claim_id = p_claim;
  INSERT INTO public.audit_events(actor_user_id, actor_role, entity_type, entity_id, event_type, request_id,
    claim_id, outcome, details)
  VALUES (uid, 'NGO', 'CLAIM', p_claim, 'HANDOVER_DISPUTE_RESPONSE', p_request, p_claim, 'SUCCESS',
    jsonb_build_object('ngo_collected', p_collected, 'reference', s.reference, 'custody_changed', false));
  result := jsonb_build_object('contract', 'geolock.handover-dispute-response.v1',
    'outcome', CASE WHEN p_collected THEN 'NGO_MAINTAINS' ELSE 'NGO_WITHDREW' END,
    'claim_id', p_claim, 'reference', s.reference, 'ngo_collected', p_collected,
    'responded_at', v_at, 'custody_changed', false);
  RETURN resolution_private.save_receipt(actor, p_request, 'HANDOVER_DISPUTE_RESPONSE', payload, result);
END $function$;

CREATE OR REPLACE FUNCTION public.store_routing_matrix_paths(p_matrix uuid, p_paths jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  m routing_private.matrices%rowtype;
  g routing_private.graphs%rowtype;
  snap text; n integer; a jsonb; fr text; tt text; i integer; j integer;
  edges integer[]; chk record; existing jsonb; incoming jsonb;
  arcs routing_private.matrix_arc_paths[] := '{}';
BEGIN
  PERFORM routing_private.worker('geolock_graph_worker');
  IF p_matrix IS NULL OR jsonb_typeof(p_paths) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'INVALID_ROUTE_PATHS';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('routing-matrix-paths:'||p_matrix::text, 0));
  SELECT * INTO m FROM routing_private.matrices WHERE matrix_id = p_matrix;
  IF NOT FOUND THEN RAISE EXCEPTION 'MATRIX_NOT_FOUND'; END IF;
  SELECT * INTO STRICT g FROM routing_private.graphs WHERE graph_id = m.graph_id;
  snap := m.body->>'network_snapshot_id';
  IF snap IS NULL OR snap IS DISTINCT FROM g.coverage_snapshot THEN
    RAISE EXCEPTION 'ROUTE_PATH_GRAPH_MISMATCH';
  END IF;
  n := jsonb_array_length(m.body->'node_order');
  IF jsonb_array_length(p_paths) <> n*(n-1) THEN RAISE EXCEPTION 'ROUTE_PATH_COVERAGE'; END IF;

  -- Shape: [from_node, to_node, [edge_id, ...]] with positive 32-bit integer edge IDs.
  FOR a IN SELECT value FROM jsonb_array_elements(p_paths) LOOP
    IF jsonb_typeof(a) IS DISTINCT FROM 'array' OR jsonb_array_length(a) <> 3
    OR jsonb_typeof(a->0) <> 'string' OR jsonb_typeof(a->1) <> 'string' OR jsonb_typeof(a->2) <> 'array'
    OR jsonb_array_length(a->2) NOT BETWEEN 1 AND 20000
    OR EXISTS (SELECT 1 FROM jsonb_array_elements(a->2) v
                WHERE jsonb_typeof(v) <> 'number' OR v::text !~ '^[1-9][0-9]{0,9}$' OR v::text::numeric > 2147483647) THEN
      RAISE EXCEPTION 'INVALID_ROUTE_PATHS';
    END IF;
  END LOOP;
  -- Exact coverage: every ordered pair of distinct matrix nodes exactly once.
  IF (SELECT count(DISTINCT (x->>0, x->>1)) FROM jsonb_array_elements(p_paths) x) <> n*(n-1)
  OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_paths) x
              WHERE x->>0 = x->>1
                 OR NOT (m.body->'node_order') ? (x->>0)
                 OR NOT (m.body->'node_order') ? (x->>1)) THEN
    RAISE EXCEPTION 'ROUTE_PATH_COVERAGE';
  END IF;

  -- Idempotent: the identical set returns its size; anything else conflicts.
  incoming := (SELECT jsonb_agg(jsonb_build_array(x->>0, x->>1, x->2) ORDER BY x->>0, x->>1) FROM jsonb_array_elements(p_paths) x);
  IF EXISTS (SELECT 1 FROM routing_private.matrix_arc_paths WHERE matrix_id = p_matrix) THEN
    existing := (SELECT jsonb_agg(jsonb_build_array(from_node, to_node, to_jsonb(edge_ids)) ORDER BY from_node, to_node)
                   FROM routing_private.matrix_arc_paths WHERE matrix_id = p_matrix);
    IF existing IS DISTINCT FROM incoming THEN RAISE EXCEPTION 'REQUEST_CONFLICT'; END IF;
    RETURN n*(n-1);
  END IF;

  FOR a IN SELECT value FROM jsonb_array_elements(incoming) LOOP
    fr := a->>0; tt := a->>1;
    edges := ARRAY(SELECT v::text::integer FROM jsonb_array_elements(a->2) WITH ORDINALITY AS e(v, k) ORDER BY k);
    SELECT ordinality::integer-1 INTO i FROM jsonb_array_elements_text(m.body->'node_order') WITH ORDINALITY WHERE value = fr;
    SELECT ordinality::integer-1 INTO j FROM jsonb_array_elements_text(m.body->'node_order') WITH ORDINALITY WHERE value = tt;
    IF m.body->'arc_status'->i->>j IS DISTINCT FROM 'AVAILABLE' THEN RAISE EXCEPTION 'ROUTE_PATH_REJECTED'; END IF;
    SELECT * INTO chk FROM routing_private.arc_path_check(edges, fr, tt, snap);
    IF chk.ok IS NOT TRUE
    OR chk.km IS DISTINCT FROM (m.body->'distance_km'->i->>j)::numeric
    OR chk.minutes IS DISTINCT FROM (m.body->'travel_minutes'->i->>j)::numeric THEN
      RAISE EXCEPTION 'ROUTE_PATH_REJECTED';
    END IF;
    arcs := arcs || ROW(p_matrix, fr, tt, edges, chk.km, chk.minutes, chk.digest, snap, clock_timestamp())::routing_private.matrix_arc_paths;
  END LOOP;
  INSERT INTO routing_private.matrix_arc_paths SELECT * FROM unnest(arcs);
  RETURN n*(n-1);
END
$function$;

CREATE OR REPLACE FUNCTION routing_private.arc_path_check(p_edges integer[], p_from text, p_to text, p_snapshot text)
 RETURNS TABLE(ok boolean, km numeric, minutes numeric, digest text)
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  WITH p AS (
    SELECT x.ord, x.edge_id, e.source_node, e.target_node,
           e.road_km::numeric AS km, e.travel_minutes::numeric AS mins,
           lag(e.target_node) OVER (ORDER BY x.ord) AS prev_target,
           (SELECT count(*) FROM public.road_network_edges d WHERE d.edge_id = x.edge_id) AS copies
      FROM unnest(p_edges) WITH ORDINALITY AS x(edge_id, ord)
      LEFT JOIN public.road_network_edges e ON e.edge_id = x.edge_id
  )
  SELECT coalesce(
           cardinality(p_edges) BETWEEN 1 AND 20000
           AND count(*) = cardinality(p_edges)
           AND bool_and(p.copies = 1)
           AND bool_and(p.ord = 1 OR p.source_node = p.prev_target)
           AND max(p.source_node) FILTER (WHERE p.ord = 1) = fleet_private.road_node_key(p_from)
           AND max(p.target_node) FILTER (WHERE p.ord = cardinality(p_edges)) = fleet_private.road_node_key(p_to)
           AND bool_and(EXISTS (SELECT 1 FROM public.road_network_nodes n
                                 WHERE n.osm_node_id = p.target_node AND n.network_snapshot_id = p_snapshot AND n.active_flag))
           AND EXISTS (SELECT 1 FROM public.road_network_nodes n
                        WHERE n.osm_node_id = fleet_private.road_node_key(p_from) AND n.network_snapshot_id = p_snapshot AND n.active_flag),
           false),
         sum(p.km), sum(p.mins),
         md5(string_agg(concat_ws(':', p.edge_id, p.source_node, p.target_node, p.km, p.mins), ',' ORDER BY p.ord))
    FROM p
$function$;

CREATE OR REPLACE FUNCTION routing_private.claim_pickup_window(p_listing uuid, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
-- Early claim feasibility (not a route guarantee). With the active (newest) routing
-- policy, can a permitted pickup of this listing finish before the lease a claim made at
-- p_at would receive expires? Reuses routing_private.task_window (donation availability,
-- listing expiry, service minutes, routing policy v3 pickup hours via
-- permitted_pickup_interval) with the planning horizon replaced by the claim lease, and
-- the per-task lease rule of routing_private.admissible: the earliest service completion
-- plus the dispatch margin must be strictly before lease expiry. Missing policy, lease
-- configuration or hub hours fail closed.
DECLARE
 l public.listings%rowtype; pol jsonb; pol_id uuid; mins integer; hub jsonb; p jsonb; w jsonb;
 service numeric; margin numeric; lease_end timestamptz; ok boolean;
BEGIN
 IF p_at IS NULL THEN RAISE EXCEPTION 'CLAIM_WINDOW_TIME_REQUIRED'; END IF;
 SELECT * INTO l FROM public.listings WHERE listing_id=p_listing;
 IF NOT FOUND THEN
  RETURN jsonb_build_object('feasible',false,'reason','LISTING_NOT_FOUND');
 END IF;
 SELECT policy_id,body INTO pol_id,pol FROM routing_private.policies ORDER BY created_at DESC,policy_id LIMIT 1;
 SELECT claim_lease_minutes INTO mins FROM public.coordination_config WHERE singleton;
 margin:=(pol->>'dispatch_margin_minutes')::numeric;
 IF pol IS NULL OR mins IS NULL OR mins<=0 OR margin IS NULL OR margin<0
    OR (pol->>'direct_service_minutes') IS NULL OR (pol->>'hub_service_minutes') IS NULL THEN
  RETURN jsonb_build_object('feasible',false,'reason','PICKUP_WINDOW_UNAVAILABLE',
    'detail','ROUTING_POLICY_OR_LEASE_NOT_CONFIGURED','source_type',l.source_type);
 END IF;
 IF l.source_type='HUB_BATCH' THEN
  -- Latest committed hours: FOR SHARE waits for an in-flight hours update
  -- (set_my_hub_service_rules holds the hub row FOR UPDATE) and blocks a new one
  -- until this claim commits. Hubs are always locked after donations (claim_listing,
  -- cancel_donation, confirm_hub_receipt, publish_whole_donation_batch), so this
  -- keeps the existing lock order.
  SELECT jsonb_build_object('hub_id',h.hub_id,'active_flag',h.active_flag,
           'operating_hours',h.operating_hours)
    INTO hub
    FROM public.hub_batches b JOIN public.community_hubs h ON h.hub_id=b.hub_id
   WHERE b.batch_id=l.batch_id
   FOR SHARE OF h;
 END IF;
 -- Same listing/donation/hub fields routing_private.observe_task gives task_window.
 p:=jsonb_build_object('listing',to_jsonb(l),'hub',hub,
   'donations',(SELECT coalesce(jsonb_agg(jsonb_build_object('donation_id',d.donation_id,
       'availability_start',d.availability_start,'availability_end',d.availability_end)
       ORDER BY d.donation_id),'[]')
     FROM public.donations d
    WHERE d.donation_id=l.donation_id OR d.donation_id IN(SELECT donation_id
      FROM public.hub_batch_members WHERE batch_id=l.batch_id AND membership_status='ACTIVE')));
 lease_end:=p_at+make_interval(mins=>mins);
 w:=routing_private.task_window(p,p_at,pol||jsonb_build_object('horizon_minutes',mins));
 service:=(w->>'service')::numeric;
 ok:=service IS NOT NULL
  AND (w->>'end')::timestamptz>=(w->>'start')::timestamptz+make_interval(secs=>(service*60)::double precision)
  AND lease_end>(w->>'start')::timestamptz+make_interval(secs=>((service+margin)*60)::double precision);
 RETURN jsonb_build_object('feasible',coalesce(ok,false),
   'reason',CASE WHEN coalesce(ok,false) THEN NULL ELSE 'PICKUP_WINDOW_UNAVAILABLE' END,
   'source_type',l.source_type,'policy_id',pol_id,'checked_at',p_at,
   'lease_expires_at',lease_end,'pickup_window',w);
END $function$;

CREATE OR REPLACE FUNCTION routing_private.dispatch_untouched(p_obs jsonb, p_dispatch xid8)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
-- True only when every donation of the observed stop still is the row version that
-- the dispatch transaction wrote: its xmin equals the (32-bit) transaction id saved
-- in routing_private.items.dispatch_xid by authorize_and_start_my_route / start_pickup.
-- A later UPDATE of the donation (any column, including a timestamp-only update)
-- creates a new row version with a different xmin, so the dispatch normalisation is
-- then not applied and the stop stays SOURCE_STALE. Row locks do not change xmin.
-- Missing dispatch id, missing donations or an unknown donation: false (fail closed).
 SELECT p_dispatch IS NOT NULL
   AND jsonb_typeof(p_obs->'donations')='array'
   AND jsonb_array_length(p_obs->'donations')>0
   AND NOT EXISTS(
     SELECT 1 FROM jsonb_array_elements(p_obs->'donations') o(v)
     LEFT JOIN public.donations d ON d.donation_id=(o.v->>'donation_id')::uuid
     WHERE d.donation_id IS NULL
        OR d.xmin::text IS DISTINCT FROM ((p_dispatch::text::numeric % 4294967296)::bigint)::text)
$function$;

CREATE OR REPLACE FUNCTION routing_private.dispatched_observation(p_obs jsonb, p_snap jsonb)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
-- The observation a dispatched stop is expected to have, expressed in the terms of
-- its planning snapshot: for each donation that made exactly the dispatch
-- transition (planned CLAIMED, now PICKUP_IN_PROGRESS, same donation_id) the
-- planned donation_status and updated_at are put back. Nothing else is touched, so
-- any other change (weight, location, availability, membership, listing, claim,
-- lease, batch, hub, inventory) still changes the digest. Only applies while the
-- task is DISPATCHED; otherwise the observation is returned unchanged.
 SELECT CASE WHEN p_snap IS NULL OR p_obs->'task'->>'task_status' IS DISTINCT FROM 'DISPATCHED'
               OR jsonb_typeof(p_obs->'donations') IS DISTINCT FROM 'array'
   THEN p_obs
   ELSE jsonb_set(p_obs,'{donations}',(
     SELECT coalesce(jsonb_agg(CASE
       WHEN sd.v IS NOT NULL AND sd.v->>'donation_status'='CLAIMED' AND cd.v->>'donation_status'='PICKUP_IN_PROGRESS'
       THEN cd.v||jsonb_build_object('donation_status',sd.v->'donation_status','updated_at',sd.v->'updated_at')
       ELSE cd.v END ORDER BY cd.n),'[]'::jsonb)
     FROM jsonb_array_elements(p_obs->'donations') WITH ORDINALITY cd(v,n)
     LEFT JOIN LATERAL (SELECT x.v FROM jsonb_array_elements(p_snap->'donations') x(v)
       WHERE x.v->>'donation_id'=cd.v->>'donation_id' LIMIT 1) sd ON true))
 END
$function$;

CREATE OR REPLACE FUNCTION routing_private.fence_expired_routing_candidate()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE horizon_end timestamptz;
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended('routing-snapshot-submission:' || NEW.snapshot_id::text, 0));
 SELECT routing_private.planning_horizon_end(s.cutoff, s.body) INTO horizon_end
 FROM routing_private.snapshots s WHERE s.snapshot_id = NEW.snapshot_id AND s.sealed_at IS NOT NULL;
 IF NOT FOUND OR horizon_end IS NULL THEN RAISE EXCEPTION 'SEALED_SNAPSHOT_REQUIRED'; END IF;
 IF clock_timestamp() >= horizon_end THEN RAISE EXCEPTION 'SNAPSHOT_EXPIRED'; END IF;
 RETURN NEW;
END
$function$;

CREATE OR REPLACE FUNCTION routing_private.geometry_leg(p_matrix uuid, p_from text, p_to text, p_visible boolean, p_kind text, p_seq integer, p_from_task uuid, p_to_task uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE a routing_private.matrix_arc_paths%rowtype; chk record; pts jsonb; base jsonb;
BEGIN
  base := jsonb_build_object('seq', p_seq, 'kind', p_kind, 'from_task_id', p_from_task, 'to_task_id', p_to_task);
  IF p_visible IS NOT TRUE THEN RETURN base || '{"status":"HIDDEN"}'; END IF;
  IF p_from IS NULL OR p_to IS NULL THEN RETURN base || '{"status":"UNAVAILABLE"}'; END IF;
  IF p_from = p_to THEN RETURN base || '{"status":"SAME_LOCATION"}'; END IF;
  SELECT * INTO a FROM routing_private.matrix_arc_paths WHERE matrix_id = p_matrix AND from_node = p_from AND to_node = p_to;
  IF NOT FOUND OR a.network_snapshot_id IS DISTINCT FROM public.geolock_active_road_snapshot() THEN
    RETURN base || '{"status":"UNAVAILABLE"}';
  END IF;
  SELECT * INTO chk FROM routing_private.arc_path_check(a.edge_ids, p_from, p_to, a.network_snapshot_id);
  IF chk.ok IS NOT TRUE OR chk.digest IS DISTINCT FROM a.edges_digest
  OR chk.km IS DISTINCT FROM a.distance_km OR chk.minutes IS DISTINCT FROM a.travel_minutes THEN
    RETURN base || '{"status":"UNAVAILABLE"}';
  END IF;
  SELECT jsonb_agg(jsonb_build_array(trim_scale(round(n.latitude::numeric, 6)), trim_scale(round(n.longitude::numeric, 6))) ORDER BY p.k) INTO pts
    FROM (SELECT 0::bigint AS k, fleet_private.road_node_key(p_from) AS node
          UNION ALL
          SELECT x.k, e.target_node FROM unnest(a.edge_ids) WITH ORDINALITY AS x(edge_id, k)
            JOIN public.road_network_edges e ON e.edge_id = x.edge_id) p
    JOIN public.road_network_nodes n ON n.osm_node_id = p.node;
  IF jsonb_array_length(pts) <> cardinality(a.edge_ids) + 1 THEN RETURN base || '{"status":"UNAVAILABLE"}'; END IF;
  RETURN base || jsonb_build_object('status', 'VERIFIED', 'distance_km', a.distance_km,
                                    'travel_minutes', a.travel_minutes, 'points', pts);
END
$function$;

CREATE OR REPLACE FUNCTION routing_private.geometry_status(p_legs jsonb, p_stored boolean)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  SELECT CASE
    WHEN NOT p_stored THEN 'UNAVAILABLE'
    WHEN NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_legs) l WHERE l->>'status' NOT IN ('VERIFIED','SAME_LOCATION')) THEN 'VERIFIED'
    WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(p_legs) l WHERE l->>'status' = 'VERIFIED') THEN 'PARTIAL'
    WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(p_legs) l WHERE l->>'status' = 'HIDDEN') THEN 'HIDDEN'
    ELSE 'UNAVAILABLE' END
$function$;

CREATE OR REPLACE FUNCTION routing_private.guard_reconciliation_report()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
BEGIN
  IF ROW(NEW.origin,NEW.report_reason,NEW.reported_by,NEW.reported_at)
     IS DISTINCT FROM ROW(OLD.origin,OLD.report_reason,OLD.reported_by,OLD.reported_at) THEN
    RAISE EXCEPTION 'UNSUCCESSFUL_PICKUP_REPORT_IMMUTABLE';
  END IF;
  RETURN NEW;
END
$function$;

CREATE OR REPLACE FUNCTION routing_private.permitted_pickup_interval(p jsonb, p_from timestamp with time zone, p_to timestamp with time zone, p_service numeric, p_household_close time without time zone)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $function$
 -- Earliest permitted interval (Asia/Kuala_Lumpur) that overlaps [p_from, p_to] for at
 -- least p_service minutes. DIRECT_DONATION: 09:00 to the policy cutoff. HUB_BATCH: the hub's
 -- operating_hours captured in the observation (a missing weekday = closed; '24:00' = end of
 -- day); invalid or missing hours give no interval. Returns NULL when nothing fits.
 SELECT jsonb_build_object('start',greatest(x.s,p_from),'end',least(x.e,p_to))
 FROM generate_series(((p_from AT TIME ZONE 'Asia/Kuala_Lumpur')::date-1)::timestamp,
                      ((p_to AT TIME ZONE 'Asia/Kuala_Lumpur')::date)::timestamp, interval '1 day') d
 CROSS JOIN LATERAL (
   SELECT '09:00'::text AS o, p_household_close::text AS c WHERE p->'listing'->>'source_type'='DIRECT_DONATION'
   UNION ALL
   SELECT iv->>'open', iv->>'close'
   FROM jsonb_array_elements(CASE WHEN p->'listing'->>'source_type'='HUB_BATCH'
                                   AND public.geolock_valid_operating_hours(p->'hub'->'operating_hours')
                                  THEN coalesce(p->'hub'->'operating_hours'->lower(to_char(d,'dy')),'[]'::jsonb)
                                  ELSE '[]'::jsonb END) iv
 ) h
 CROSS JOIN LATERAL (
   SELECT (d::date+h.o::time) AT TIME ZONE 'Asia/Kuala_Lumpur' AS s,
          CASE WHEN h.c='24:00' THEN (d::date+1)::timestamp AT TIME ZONE 'Asia/Kuala_Lumpur'
               ELSE (d::date+h.c::time) AT TIME ZONE 'Asia/Kuala_Lumpur' END AS e
 ) x
 WHERE least(x.e,p_to)>=greatest(x.s,p_from)+make_interval(secs=>(p_service*60)::double precision)
 ORDER BY x.s, x.e
 LIMIT 1
$function$;

CREATE OR REPLACE FUNCTION routing_private.planning_horizon_end(p_cutoff timestamp with time zone, p_body jsonb)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE minutes numeric;
BEGIN
 minutes := (p_body #>> '{policy,horizon_minutes}')::numeric;
 IF isfinite(p_cutoff) AND minutes > 0 AND minutes <= 1440 THEN
  RETURN p_cutoff + make_interval(secs => (minutes * 60)::double precision);
 END IF;
 RETURN NULL;
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range OR datetime_field_overflow THEN
 RETURN NULL;
END
$function$;

-- Triggers
CREATE TRIGGER claim_reconciliation_report_immutable BEFORE UPDATE ON public.claim_reconciliation_cases FOR EACH ROW EXECUTE FUNCTION routing_private.guard_reconciliation_report();
CREATE TRIGGER fence_expired_routing_candidate BEFORE INSERT ON routing_private.candidates FOR EACH ROW EXECUTE FUNCTION routing_private.fence_expired_routing_candidate();
ALTER TABLE routing_private.candidates ENABLE ALWAYS TRIGGER fence_expired_routing_candidate;
CREATE TRIGGER handover_acknowledgement_immutable BEFORE DELETE OR UPDATE ON public.handover_acknowledgements FOR EACH ROW EXECUTE FUNCTION handover_private.guard_acknowledgement();
CREATE TRIGGER handover_acknowledgement_no_truncate BEFORE TRUNCATE ON public.handover_acknowledgements FOR EACH STATEMENT EXECUTE FUNCTION handover_private.guard_acknowledgement();

ALTER TABLE public.handover_acknowledgements ENABLE ROW LEVEL SECURITY;
ALTER TABLE routing_private.matrix_arc_paths ENABLE ROW LEVEL SECURITY;
-- handover_private.config has RLS disabled on NEW KLSEL; it is reachable only through the
-- owner-only handover_private schema and SECURITY DEFINER functions.


-- 4. Privileges. Supabase grants every new public object to anon/authenticated/service_role by
--    default; each object is therefore reset and granted exactly as on NEW KLSEL.
SET search_path = public, extensions;
GRANT USAGE ON SCHEMA public TO postgres, anon, authenticated, service_role;  -- already present on Supabase
REVOKE ALL ON FUNCTION fleet_private.audit_vehicle() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION fleet_private.check_values(p_label text, p_type text, p_capacity numeric, p_fixed numeric, p_distance numeric, p_duration numeric) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION fleet_private.installation_fingerprint() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION fleet_private.require_depot(p_actor uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION fleet_private.require_ngo() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION fleet_private.road_node_key(p_node text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION fleet_private.route_vehicle_guard() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION fleet_private.vehicle_guard() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION fleet_private.vehicle_has_hold(p_vehicle uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.add_donation_image(p_donation uuid, p_storage_path text, p_content_type text, p_size_bytes integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.add_hub_batch_image(p_batch uuid, p_storage_path text, p_content_type text, p_size_bytes integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.assign_task_to_route(p_route uuid, p_task uuid, p_stop_order integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.attest_routing_candidate(p_candidate uuid, p_digest text, p_report jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.authorize_and_start_my_route(p_request uuid, p_candidate uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.authorize_my_routing_candidate(p_request uuid, p_candidate uuid, p_depart_at timestamp with time zone) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.begin_my_routing_snapshot(p_request uuid, p_policy uuid, p_vehicle_ids uuid[]) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.can_read_geolock_batch_image(p_path text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.can_read_geolock_donation_image(p_path text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cancel_claim(p_claim uuid, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cancel_donation(p_donation uuid, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cancel_my_unstarted_route(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.check_hub_batch(p_hub uuid, p_donation_ids uuid[]) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.claim_listing(p_listing uuid, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.close_my_collected_route(p_route uuid, p_depot_return_confirmed boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.close_my_resolved_route(p_route uuid, p_depot_return_confirmed boolean, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.complete_pickup(p_claim uuid, p_handover_confirmed boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.confirm_hub_receipt(p_reservation uuid, p_received_weight numeric) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.confirm_my_route_depot_checkpoint(p_route uuid, p_confirmed boolean, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.create_and_validate_donation(p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.create_donation_with_images(p_request uuid, p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text, p_images jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.create_donation_with_item_photos(p_request uuid, p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.deactivate_my_vehicle(p_vehicle_id uuid, p_expected_version bigint) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.defer_my_pickup_for_reconciliation(p_claim uuid, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.detach_my_unstarted_stop(p_route uuid, p_task uuid, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.discover_eligible_listing_cards() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.discover_eligible_listing_cards_v2() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.discover_eligible_listings() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.enforce_donation_transition() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.enforce_listing_transition() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.expire_hub_bookings(p_limit integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.finalize_route_resolution(p_case uuid, p_version bigint, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.freeze_routing_graph(p_request uuid, p_snapshot text, p_speed_profile text, p_precision_policy text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_active_road_snapshot() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_app_capabilities() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_assert_donation_lifecycle(p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_assert_donor_hub_choice(p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_assert_hub_spacing(p_hub uuid, p_lat double precision, p_lon double precision) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_assert_my_hub(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_assign_donation_item_position() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_assign_road_node() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_assign_vehicle_depot() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_backfill_road_nodes() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_donation_hub_routes(p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_hub_candidates(p_donation uuid, p_at timestamp with time zone, p_day date) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_hub_dropoff_status(p_status text, p_expires_at timestamp with time zone, p_received boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_hub_is_verified(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_hub_last_close(p_hours jsonb, p_day date) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_hub_location_sync() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_hub_open_minutes(p_hours jsonb, p_from timestamp with time zone, p_to timestamp with time zone) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_hub_reference(p_reservation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_listing_eligibility_ready(p_listing uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_listing_eligibility_trigger() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_lock_listing_donations(p_listing uuid, p_states text[]) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_min_handover_minutes() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_ngo_eligibility_ready(p_ngo uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_ngo_listing_road_check(p_ngo uuid, p_listing uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_normalise_phone(p_phone text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_prepare_listing_eligibility() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_refresh_listing_road_eligibility(p_listing uuid, p_ngo uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_refresh_ngo_road_eligibility(p_ngo uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_require_hub_open() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_require_hub_route() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_resolve_road_node(p_latitude double precision, p_longitude double precision) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_road_component(p_node text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_road_costs(p_sources bigint[], p_targets bigint[], p_center_lat double precision, p_center_lon double precision, p_radius_m double precision) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_road_eligible_km(p_ngo uuid, p_listing uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_storage_can_delete_unattached_image(p_bucket text, p_name text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_storage_can_read_image(p_bucket text, p_name text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_storage_can_upload_batch_image(p_bucket text, p_name text, p_metadata jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_storage_can_upload_donation_image(p_bucket text, p_name text, p_metadata jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_transition_listing_donations(p_listing uuid, p_from text, p_to text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_transition_listing_donations(p_listing uuid, p_from text, p_to text, p_claim uuid, p_request uuid, p_reason text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_valid_operating_hours(p_hours jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.geolock_validate_donation_at_commit() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_active_donation_categories() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_authorized_audit_events(p_entity_type text, p_entity_id uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_batch_images(p_batch uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_claimed_listing_constituents(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_claimed_listing_constituents_v2(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_claimed_listing_detail(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_claimed_listing_items(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_donation_images(p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_eligible_listing_constituents(p_listing uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_eligible_listing_constituents_v2(p_listing uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_eligible_listing_items(p_listing uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_hub_batch_details(p_hub uuid, p_batch uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_hub_dashboard(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_hub_donation_covers(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_hub_options(p_donation uuid, p_dropoff_date date) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_authorized_route(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_authorized_route_pre_coordination(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_authorized_route_pre_deferral(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_claim_cards() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_claim_cards_v2() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_claim_coordination(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_claim_reconciliation_receipt(p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_claims() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_coordination_receipt(p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_deferred_pickup_receipt(p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_donation_claim_reconciliation(p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_donation_coordination(p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_donation_dashboard() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_donation_dashboard_v2() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_donation_dashboard_v3() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_donation_detail(p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_donation_items(p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_donation_route_resolution(p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_donations() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_activity(p_hub uuid, p_limit integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_admin_status() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_batches_dashboard(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_donation_detail(p_hub uuid, p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_donation_items(p_hub uuid, p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_dropoff(p_donation uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_dropoffs(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_inventory(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_inventory_v2(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_listings(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_reservations(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hub_service_rules(p_hub uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_hubs() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_mixed_route_close_receipt(p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_ngo_eligibility_refresh_status() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_profile() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_reconciliation_cases() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_route_candidate_status(p_candidate uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_route_resolution(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_route_resolution_receipt(p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_route_start_receipt(p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_routing_authorization_receipt(p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_routing_overview() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_route_resolution_for_operator(p_case uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.guard_batch_immutability() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.guard_donation_items() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.install_routing_policy(p_request uuid, p_body jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.list_my_route_resolution_cases() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.list_my_vehicles() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.prevent_audit_mutation() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.prevent_role_change() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.preview_location_routing(p_latitude double precision, p_longitude double precision) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.process_listing_eligibility_refresh_jobs() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.process_ngo_eligibility_refresh_jobs() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.publish_whole_donation_batch(p_hub uuid, p_donation_ids uuid[]) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.read_frozen_routing_graph(p_graph uuid, p_after_node bigint, p_after_edge integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.read_pending_routing_snapshot(p_snapshot uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.read_routing_snapshot_bundle(p_snapshot uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.read_routing_work_item(p_candidate uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.recover_expired_claims(p_limit integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.register_community_hub(p_name text, p_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric, p_road_node text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.register_my_hub(p_hub_name text, p_hub_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric, p_contact_phone text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.register_my_vehicle(p_request_id uuid, p_label text, p_vehicle_type text, p_capacity_kg numeric, p_fixed_cost_rm numeric, p_distance_cost_rm_per_km numeric, p_max_route_duration_min numeric, p_available boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.register_role_profile(p_full_name text, p_role text, p_phone text, p_ngo_name text, p_operating_address text, p_latitude double precision, p_longitude double precision, p_road_node_id text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.register_route_test_provenance(p_run uuid, p_manifest text, p_ngo uuid, p_vehicle uuid, p_claims uuid[], p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.report_my_route_interruption(p_route uuid, p_reason text, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.report_route_resolution_incident(p_case uuid, p_task uuid, p_assertion text, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.require_donation_photo_before_commit() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.reserve_hub_capacity(p_donation uuid, p_hub uuid, p_dropoff_date date) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.resolve_my_claim_reconciliation(p_claim uuid, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.review_my_claim_reconciliation(p_claim uuid, p_action text, p_expected_version bigint, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.seal_routing_snapshot(p_snapshot uuid, p_matrix uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.set_my_hub_service_rules(p_hub uuid, p_category_ids uuid[], p_operating_hours jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.set_my_vehicle_availability(p_vehicle_id uuid, p_expected_version bigint, p_available boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.set_ngo_operating_location(p_operating_address text, p_latitude double precision, p_longitude double precision) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.start_pickup(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.store_routing_matrix(p_request uuid, p_graph uuid, p_body jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.submit_claim_reconciliation(p_claim uuid, p_handover_confirmed boolean, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.submit_claim_reconciliation_v2(p_claim uuid, p_handover_confirmed boolean, p_expected_round integer, p_expected_version bigint, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.submit_route_resolution_evidence(p_case uuid, p_task uuid, p_assertion text, p_version bigint, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.submit_routing_candidate(p_request uuid, p_snapshot uuid, p_body jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.update_my_hub(p_hub uuid, p_name text, p_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.update_my_profile(p_full_name text, p_phone text, p_ngo_name text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.update_my_vehicle(p_vehicle_id uuid, p_expected_version bigint, p_label text, p_vehicle_type text, p_capacity_kg numeric, p_fixed_cost_rm numeric, p_distance_cost_rm_per_km numeric, p_max_route_duration_min numeric) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.verify_my_hub_admin(p_contact_phone text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.verify_ngo_location(p_ngo uuid, p_verified boolean, p_reason text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.actor_key() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.allowed(p_case uuid, p_actor uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.assert_test_scope(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.audit(p_route uuid, p_case uuid, p_event text, p_request uuid, p_details jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.audit_provenance() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.immutable() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.latest(p_case uuid, p_task uuid, p_actor uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.lock_case(p_case uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.manifest(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.operator_key() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.receipt(p_actor text, p_request uuid, p_operation text, p_payload jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.release_allowed(p_donation uuid, p_target text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.require_enabled() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.save_receipt(p_actor text, p_request uuid, p_operation text, p_payload jsonb, p_result jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.test_metadata(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION resolution_private.test_scope_guard() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.actor_lock(p_ngo uuid, p_active boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.admissible(p jsonb, p_ngo uuid, p_cut timestamp with time zone, p_policy jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.append_only() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.arc(p_matrix jsonb, p_from text, p_to text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.can_cancel_released_unstarted(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.candidate_deadline(p_candidate uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.check_remaining(p_route uuid, p_next uuid, p_now timestamp with time zone) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.claim_eligibility_costs(p_sources bigint[], p_targets bigint[], p_anchor bigint, p_snapshot text, p_radius integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.claim_eligibility_search_radius(p_snapshot text, p_radius integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.close_collected(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_blocker(p_claim uuid, p_handover boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_can_cancel(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_can_review(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_checkpoint(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_checkpoint_required(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_context(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_counterpart(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_decide(p_claim uuid, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_expired_released_listing(p_listing uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_immutable_evidence() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_listing_window_valid(p_listing uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_location_allowed(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_release_allowed(p_donation uuid, p_target text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_route_kind(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_safe_released(p_route uuid, p_task uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_snapshot_for_client(p_snapshot jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.coord_votes(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.finish_reconciled_collection(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.freeze_network() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.guard_deferred_transition() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.has_recorded_pickup(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.hash(p jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.is_detached(p_route uuid, p_task uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.legacy_complete_pickup(p_claim uuid, p_handover_confirmed boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.legacy_start_pickup(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.lock_reconciliation_scope(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.lock_route(p_route uuid, p_active boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.lock_route_for_recovery(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.lock_sources(p_tasks uuid[]) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.mark_deferred_collection() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.network_digest(p_table text, p_key text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.ngo_observation(p_ngo uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.observe_task(p_task uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.per_task_lease(p_policy jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.permit_reconciled_collection(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.permitted_pickup_interval(p jsonb, p_from timestamp with time zone, p_to timestamp with time zone, p_service numeric) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.project_remaining(p_route uuid, p_now timestamp with time zone) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.reconciliation_participant(p_claim uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.record_deferred_event() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.reject_private_history_mutation() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.release_expired_unstarted_stop(p_claim uuid, p_task uuid, p_ngo uuid, p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.restrict_to_pickup_hours(p jsonb, w jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.route_view_phase2(p_route uuid, v jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.snapshot_guard() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.snapshot_task(p_body jsonb, p_task uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.task_digest(p jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.task_guard() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.task_window(p jsonb, p_cut timestamp with time zone, p_policy jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.worker(p_role text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.add_donation_image(p_donation uuid, p_storage_path text, p_content_type text, p_size_bytes integer) TO anon;
GRANT EXECUTE ON FUNCTION public.add_donation_image(p_donation uuid, p_storage_path text, p_content_type text, p_size_bytes integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.add_donation_image(p_donation uuid, p_storage_path text, p_content_type text, p_size_bytes integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.add_hub_batch_image(p_batch uuid, p_storage_path text, p_content_type text, p_size_bytes integer) TO anon;
GRANT EXECUTE ON FUNCTION public.add_hub_batch_image(p_batch uuid, p_storage_path text, p_content_type text, p_size_bytes integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.add_hub_batch_image(p_batch uuid, p_storage_path text, p_content_type text, p_size_bytes integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.attest_routing_candidate(p_candidate uuid, p_digest text, p_report jsonb) TO geolock_validator;
GRANT EXECUTE ON FUNCTION public.authorize_and_start_my_route(p_request uuid, p_candidate uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.begin_my_routing_snapshot(p_request uuid, p_policy uuid, p_vehicle_ids uuid[]) TO authenticated;
GRANT EXECUTE ON FUNCTION public.can_read_geolock_batch_image(p_path text) TO anon;
GRANT EXECUTE ON FUNCTION public.can_read_geolock_batch_image(p_path text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.can_read_geolock_batch_image(p_path text) TO service_role;
GRANT EXECUTE ON FUNCTION public.can_read_geolock_donation_image(p_path text) TO anon;
GRANT EXECUTE ON FUNCTION public.can_read_geolock_donation_image(p_path text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.can_read_geolock_donation_image(p_path text) TO service_role;
GRANT EXECUTE ON FUNCTION public.cancel_claim(p_claim uuid, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_claim(p_claim uuid, p_request uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.cancel_donation(p_donation uuid, p_request uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.cancel_donation(p_donation uuid, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_donation(p_donation uuid, p_request uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.cancel_my_unstarted_route(p_route uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.check_hub_batch(p_hub uuid, p_donation_ids uuid[]) TO authenticated;
GRANT EXECUTE ON FUNCTION public.check_hub_batch(p_hub uuid, p_donation_ids uuid[]) TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_listing(p_listing uuid, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.claim_listing(p_listing uuid, p_request uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.close_my_collected_route(p_route uuid, p_depot_return_confirmed boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.close_my_resolved_route(p_route uuid, p_depot_return_confirmed boolean, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.complete_pickup(p_claim uuid, p_handover_confirmed boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_hub_receipt(p_reservation uuid, p_received_weight numeric) TO anon;
GRANT EXECUTE ON FUNCTION public.confirm_hub_receipt(p_reservation uuid, p_received_weight numeric) TO authenticated;
GRANT EXECUTE ON FUNCTION public.confirm_hub_receipt(p_reservation uuid, p_received_weight numeric) TO service_role;
GRANT EXECUTE ON FUNCTION public.confirm_my_route_depot_checkpoint(p_route uuid, p_confirmed boolean, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_and_validate_donation(p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text) TO anon;
GRANT EXECUTE ON FUNCTION public.create_and_validate_donation(p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_and_validate_donation(p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text) TO service_role;
GRANT EXECUTE ON FUNCTION public.create_donation_with_images(p_request uuid, p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text, p_images jsonb) TO anon;
GRANT EXECUTE ON FUNCTION public.create_donation_with_images(p_request uuid, p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text, p_images jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_donation_with_images(p_request uuid, p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text, p_images jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.create_donation_with_item_photos(p_request uuid, p_title text, p_description text, p_pickup_address text, p_latitude double precision, p_longitude double precision, p_items jsonb, p_pickup_road_node_id text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.deactivate_my_vehicle(p_vehicle_id uuid, p_expected_version bigint) TO authenticated;
GRANT EXECUTE ON FUNCTION public.defer_my_pickup_for_reconciliation(p_claim uuid, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.detach_my_unstarted_stop(p_route uuid, p_task uuid, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.discover_eligible_listing_cards() TO anon;
GRANT EXECUTE ON FUNCTION public.discover_eligible_listing_cards() TO authenticated;
GRANT EXECUTE ON FUNCTION public.discover_eligible_listing_cards() TO service_role;
GRANT EXECUTE ON FUNCTION public.discover_eligible_listing_cards_v2() TO authenticated;
GRANT EXECUTE ON FUNCTION public.discover_eligible_listings() TO anon;
GRANT EXECUTE ON FUNCTION public.discover_eligible_listings() TO authenticated;
GRANT EXECUTE ON FUNCTION public.discover_eligible_listings() TO service_role;
GRANT EXECUTE ON FUNCTION public.enforce_donation_transition() TO anon;
GRANT EXECUTE ON FUNCTION public.enforce_donation_transition() TO authenticated;
GRANT EXECUTE ON FUNCTION public.enforce_donation_transition() TO service_role;
GRANT EXECUTE ON FUNCTION public.enforce_listing_transition() TO anon;
GRANT EXECUTE ON FUNCTION public.enforce_listing_transition() TO authenticated;
GRANT EXECUTE ON FUNCTION public.enforce_listing_transition() TO service_role;
GRANT EXECUTE ON FUNCTION public.finalize_route_resolution(p_case uuid, p_version bigint, p_request uuid) TO geolock_route_resolver;
GRANT EXECUTE ON FUNCTION public.freeze_routing_graph(p_request uuid, p_snapshot text, p_speed_profile text, p_precision_policy text) TO geolock_graph_worker;
GRANT EXECUTE ON FUNCTION public.geolock_active_road_snapshot() TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_app_capabilities() TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_app_capabilities() TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_assert_donor_hub_choice(p_donation uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_assert_hub_spacing(p_hub uuid, p_lat double precision, p_lon double precision) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_assert_my_hub(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_assign_road_node() TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_assign_vehicle_depot() TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_backfill_road_nodes() TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_donation_hub_routes(p_donation uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_hub_candidates(p_donation uuid, p_at timestamp with time zone, p_day date) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_hub_dropoff_status(p_status text, p_expires_at timestamp with time zone, p_received boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_hub_dropoff_status(p_status text, p_expires_at timestamp with time zone, p_received boolean) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_hub_is_verified(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_hub_last_close(p_hours jsonb, p_day date) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_hub_location_sync() TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_hub_open_minutes(p_hours jsonb, p_from timestamp with time zone, p_to timestamp with time zone) TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_hub_open_minutes(p_hours jsonb, p_from timestamp with time zone, p_to timestamp with time zone) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_hub_reference(p_reservation uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_hub_reference(p_reservation uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_min_handover_minutes() TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_min_handover_minutes() TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_ngo_listing_road_check(p_ngo uuid, p_listing uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_normalise_phone(p_phone text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_normalise_phone(p_phone text) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_refresh_listing_road_eligibility(p_listing uuid, p_ngo uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_refresh_ngo_road_eligibility(p_ngo uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_require_hub_open() TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_require_hub_route() TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_resolve_road_node(p_latitude double precision, p_longitude double precision) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_road_component(p_node text) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_road_costs(p_sources bigint[], p_targets bigint[], p_center_lat double precision, p_center_lon double precision, p_radius_m double precision) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_road_eligible_km(p_ngo uuid, p_listing uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_storage_can_delete_unattached_image(p_bucket text, p_name text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_storage_can_delete_unattached_image(p_bucket text, p_name text) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_storage_can_read_image(p_bucket text, p_name text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_storage_can_read_image(p_bucket text, p_name text) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_storage_can_upload_batch_image(p_bucket text, p_name text, p_metadata jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_storage_can_upload_batch_image(p_bucket text, p_name text, p_metadata jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_storage_can_upload_donation_image(p_bucket text, p_name text, p_metadata jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_storage_can_upload_donation_image(p_bucket text, p_name text, p_metadata jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.geolock_valid_operating_hours(p_hours jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.geolock_valid_operating_hours(p_hours jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_active_donation_categories() TO anon;
GRANT EXECUTE ON FUNCTION public.get_active_donation_categories() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_active_donation_categories() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_authorized_audit_events(p_entity_type text, p_entity_id uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_authorized_audit_events(p_entity_type text, p_entity_id uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_batch_images(p_batch uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_batch_images(p_batch uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_batch_images(p_batch uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_claimed_listing_constituents(p_claim uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_claimed_listing_constituents(p_claim uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_claimed_listing_constituents(p_claim uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_claimed_listing_constituents_v2(p_claim uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_claimed_listing_detail(p_claim uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_claimed_listing_detail(p_claim uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_claimed_listing_detail(p_claim uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_claimed_listing_items(p_claim uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_donation_images(p_donation uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_donation_images(p_donation uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_donation_images(p_donation uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_eligible_listing_constituents(p_listing uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_eligible_listing_constituents(p_listing uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_eligible_listing_constituents(p_listing uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_eligible_listing_constituents_v2(p_listing uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_eligible_listing_items(p_listing uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_hub_batch_details(p_hub uuid, p_batch uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_hub_batch_details(p_hub uuid, p_batch uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_hub_batch_details(p_hub uuid, p_batch uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_hub_dashboard(p_hub uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_hub_dashboard(p_hub uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_hub_dashboard(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_hub_donation_covers(p_hub uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_hub_donation_covers(p_hub uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_hub_donation_covers(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_hub_options(p_donation uuid, p_dropoff_date date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_hub_options(p_donation uuid, p_dropoff_date date) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_authorized_route(p_route uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_authorized_route_pre_deferral(p_route uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_claim_cards() TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_claim_cards() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_claim_cards() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_claim_cards_v2() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_claim_cards_v2() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_claim_coordination(p_claim uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_claim_reconciliation_receipt(p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_claims() TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_claims() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_claims() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_coordination_receipt(p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_deferred_pickup_receipt(p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_donation_claim_reconciliation(p_donation uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_donation_coordination(p_donation uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_donation_dashboard() TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_donation_dashboard() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_donation_dashboard() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_donation_dashboard_v2() TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_donation_dashboard_v2() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_donation_dashboard_v2() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_donation_dashboard_v3() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_donation_detail(p_donation uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_donation_detail(p_donation uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_donation_detail(p_donation uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_donation_items(p_donation uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_donation_route_resolution(p_donation uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_donations() TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_donations() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_donations() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_activity(p_hub uuid, p_limit integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_activity(p_hub uuid, p_limit integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_admin_status() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_admin_status() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_batches_dashboard(p_hub uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_hub_batches_dashboard(p_hub uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_batches_dashboard(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_donation_detail(p_hub uuid, p_donation uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_donation_detail(p_hub uuid, p_donation uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_donation_items(p_hub uuid, p_donation uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_dropoff(p_donation uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_dropoff(p_donation uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_dropoffs(p_hub uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_dropoffs(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_inventory(p_hub uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_hub_inventory(p_hub uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_inventory(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_inventory_v2(p_hub uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_inventory_v2(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_listings(p_hub uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_listings(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_reservations(p_hub uuid) TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_hub_reservations(p_hub uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_reservations(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hub_service_rules(p_hub uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hub_service_rules(p_hub uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_hubs() TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_hubs() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_hubs() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_mixed_route_close_receipt(p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_ngo_eligibility_refresh_status() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_ngo_eligibility_refresh_status() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_profile() TO anon;
GRANT EXECUTE ON FUNCTION public.get_my_profile() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_profile() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_reconciliation_cases() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_reconciliation_cases() TO service_role;
GRANT EXECUTE ON FUNCTION public.get_my_route_candidate_status(p_candidate uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_route_resolution(p_route uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_route_resolution_receipt(p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_route_resolution_receipt(p_request uuid) TO geolock_route_resolver;
GRANT EXECUTE ON FUNCTION public.get_my_route_start_receipt(p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_routing_authorization_receipt(p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_routing_overview() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_route_resolution_for_operator(p_case uuid) TO geolock_route_resolver;
GRANT EXECUTE ON FUNCTION public.guard_batch_immutability() TO anon;
GRANT EXECUTE ON FUNCTION public.guard_batch_immutability() TO authenticated;
GRANT EXECUTE ON FUNCTION public.guard_batch_immutability() TO service_role;
GRANT EXECUTE ON FUNCTION public.guard_donation_items() TO anon;
GRANT EXECUTE ON FUNCTION public.guard_donation_items() TO authenticated;
GRANT EXECUTE ON FUNCTION public.guard_donation_items() TO service_role;
GRANT EXECUTE ON FUNCTION public.install_routing_policy(p_request uuid, p_body jsonb) TO geolock_graph_worker;
GRANT EXECUTE ON FUNCTION public.list_my_route_resolution_cases() TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_my_vehicles() TO authenticated;
GRANT EXECUTE ON FUNCTION public.prevent_audit_mutation() TO anon;
GRANT EXECUTE ON FUNCTION public.prevent_audit_mutation() TO authenticated;
GRANT EXECUTE ON FUNCTION public.prevent_audit_mutation() TO service_role;
GRANT EXECUTE ON FUNCTION public.prevent_role_change() TO anon;
GRANT EXECUTE ON FUNCTION public.prevent_role_change() TO authenticated;
GRANT EXECUTE ON FUNCTION public.prevent_role_change() TO service_role;
GRANT EXECUTE ON FUNCTION public.preview_location_routing(p_latitude double precision, p_longitude double precision) TO authenticated;
GRANT EXECUTE ON FUNCTION public.preview_location_routing(p_latitude double precision, p_longitude double precision) TO service_role;
GRANT EXECUTE ON FUNCTION public.publish_whole_donation_batch(p_hub uuid, p_donation_ids uuid[]) TO anon;
GRANT EXECUTE ON FUNCTION public.publish_whole_donation_batch(p_hub uuid, p_donation_ids uuid[]) TO authenticated;
GRANT EXECUTE ON FUNCTION public.publish_whole_donation_batch(p_hub uuid, p_donation_ids uuid[]) TO service_role;
GRANT EXECUTE ON FUNCTION public.read_frozen_routing_graph(p_graph uuid, p_after_node bigint, p_after_edge integer) TO geolock_graph_worker;
GRANT EXECUTE ON FUNCTION public.read_pending_routing_snapshot(p_snapshot uuid) TO geolock_planner;
GRANT EXECUTE ON FUNCTION public.read_routing_snapshot_bundle(p_snapshot uuid) TO geolock_planner;
GRANT EXECUTE ON FUNCTION public.read_routing_work_item(p_candidate uuid) TO geolock_validator;
GRANT EXECUTE ON FUNCTION public.recover_expired_claims(p_limit integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.register_community_hub(p_name text, p_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric, p_road_node text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.register_community_hub(p_name text, p_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric, p_road_node text) TO service_role;
GRANT EXECUTE ON FUNCTION public.register_my_hub(p_hub_name text, p_hub_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric, p_contact_phone text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.register_my_hub(p_hub_name text, p_hub_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric, p_contact_phone text) TO service_role;
GRANT EXECUTE ON FUNCTION public.register_my_vehicle(p_request_id uuid, p_label text, p_vehicle_type text, p_capacity_kg numeric, p_fixed_cost_rm numeric, p_distance_cost_rm_per_km numeric, p_max_route_duration_min numeric, p_available boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.register_role_profile(p_full_name text, p_role text, p_phone text, p_ngo_name text, p_operating_address text, p_latitude double precision, p_longitude double precision, p_road_node_id text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.register_role_profile(p_full_name text, p_role text, p_phone text, p_ngo_name text, p_operating_address text, p_latitude double precision, p_longitude double precision, p_road_node_id text) TO service_role;
GRANT EXECUTE ON FUNCTION public.register_route_test_provenance(p_run uuid, p_manifest text, p_ngo uuid, p_vehicle uuid, p_claims uuid[], p_request uuid) TO geolock_route_resolver;
GRANT EXECUTE ON FUNCTION public.report_my_route_interruption(p_route uuid, p_reason text, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.report_route_resolution_incident(p_case uuid, p_task uuid, p_assertion text, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.require_donation_photo_before_commit() TO anon;
GRANT EXECUTE ON FUNCTION public.require_donation_photo_before_commit() TO authenticated;
GRANT EXECUTE ON FUNCTION public.require_donation_photo_before_commit() TO service_role;
GRANT EXECUTE ON FUNCTION public.reserve_hub_capacity(p_donation uuid, p_hub uuid, p_dropoff_date date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_hub_capacity(p_donation uuid, p_hub uuid, p_dropoff_date date) TO service_role;
GRANT EXECUTE ON FUNCTION public.resolve_my_claim_reconciliation(p_claim uuid, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.review_my_claim_reconciliation(p_claim uuid, p_action text, p_expected_version bigint, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.seal_routing_snapshot(p_snapshot uuid, p_matrix uuid) TO geolock_planner;
GRANT EXECUTE ON FUNCTION public.set_my_hub_service_rules(p_hub uuid, p_category_ids uuid[], p_operating_hours jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_my_hub_service_rules(p_hub uuid, p_category_ids uuid[], p_operating_hours jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.set_my_vehicle_availability(p_vehicle_id uuid, p_expected_version bigint, p_available boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_ngo_operating_location(p_operating_address text, p_latitude double precision, p_longitude double precision) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_ngo_operating_location(p_operating_address text, p_latitude double precision, p_longitude double precision) TO service_role;
GRANT EXECUTE ON FUNCTION public.start_pickup(p_claim uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.store_routing_matrix(p_request uuid, p_graph uuid, p_body jsonb) TO geolock_graph_worker;
GRANT EXECUTE ON FUNCTION public.submit_claim_reconciliation(p_claim uuid, p_handover_confirmed boolean, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_claim_reconciliation(p_claim uuid, p_handover_confirmed boolean, p_request uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.submit_claim_reconciliation_v2(p_claim uuid, p_handover_confirmed boolean, p_expected_round integer, p_expected_version bigint, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_route_resolution_evidence(p_case uuid, p_task uuid, p_assertion text, p_version bigint, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_routing_candidate(p_request uuid, p_snapshot uuid, p_body jsonb) TO geolock_planner;
GRANT EXECUTE ON FUNCTION public.update_my_hub(p_hub uuid, p_name text, p_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_my_hub(p_hub uuid, p_name text, p_address text, p_lat double precision, p_lon double precision, p_capacity_kg numeric) TO service_role;
GRANT EXECUTE ON FUNCTION public.update_my_profile(p_full_name text, p_phone text, p_ngo_name text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_my_profile(p_full_name text, p_phone text, p_ngo_name text) TO service_role;
GRANT EXECUTE ON FUNCTION public.update_my_vehicle(p_vehicle_id uuid, p_expected_version bigint, p_label text, p_vehicle_type text, p_capacity_kg numeric, p_fixed_cost_rm numeric, p_distance_cost_rm_per_km numeric, p_max_route_duration_min numeric) TO authenticated;
GRANT EXECUTE ON FUNCTION public.verify_my_hub_admin(p_contact_phone text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.verify_my_hub_admin(p_contact_phone text) TO service_role;
GRANT EXECUTE ON FUNCTION public.verify_ngo_location(p_ngo uuid, p_verified boolean, p_reason text) TO service_role;
REVOKE ALL ON TABLE public.active_task_route_assignments FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.audit_events FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.claim_cancellation_requests FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.claim_leases FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.claim_reconciliation_cases FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.claim_reconciliation_evidence FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.claim_requests FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.community_hubs FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.coordination_config FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.donation_cancellation_requests FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.donation_categories FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.donation_claims FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.donation_create_requests FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.donation_images FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.donation_items FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.donations FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.donor_profiles FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.hub_accepted_categories FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.hub_admin_profiles FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.hub_batch_images FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.hub_batch_members FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.hub_batches FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.hub_inventory FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.hub_receipts FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.hub_reservations FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.listing_eligibility_refresh_jobs FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON SEQUENCE public.listing_eligibility_refresh_jobs_job_id_seq FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.listings FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.ngo_eligibility_refresh_jobs FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON SEQUENCE public.ngo_eligibility_refresh_jobs_job_id_seq FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.ngo_listing_road_eligibility FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.ngo_profiles FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.operation_failure_events FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.pickup_route_stops FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.pickup_routes FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.pickup_tasks FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.road_network_coverage FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.road_network_edges FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON SEQUENCE public.road_network_edges_edge_id_seq FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.road_network_nodes FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.user_profiles FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.vehicles FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.cases FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.config FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.evidence FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.finalizations FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.incidents FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.items FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.operators FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.permits FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.releases FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.requests FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE resolution_private.test_runs FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.bindings FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.cancelled_stop_history FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.candidates FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.coord_current_evidence FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.deferred_events FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.deferred_release_permits FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.deferred_requests FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.deferred_stops FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.detached_stops FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.graphs FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.items FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.legacy_inflight FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.matrices FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.mixed_route_closures FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.policies FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.requests FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.snapshots FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.validations FROM PUBLIC, anon, authenticated, service_role;
GRANT REFERENCES, SELECT, TRIGGER ON TABLE public.active_task_route_assignments TO anon;
GRANT REFERENCES, SELECT, TRIGGER ON TABLE public.active_task_route_assignments TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.active_task_route_assignments TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.audit_events TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.audit_events TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.audit_events TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.claim_cancellation_requests TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.claim_leases TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.claim_leases TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.claim_leases TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.claim_reconciliation_cases TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.claim_reconciliation_evidence TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.claim_requests TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.claim_requests TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.claim_requests TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.community_hubs TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.community_hubs TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.community_hubs TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.coordination_config TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.coordination_config TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.coordination_config TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_cancellation_requests TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_cancellation_requests TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_cancellation_requests TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_categories TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_categories TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_categories TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_claims TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_claims TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_claims TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_create_requests TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_create_requests TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_create_requests TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_images TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_images TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_images TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_items TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_items TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donation_items TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donations TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donations TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donations TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donor_profiles TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donor_profiles TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.donor_profiles TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_accepted_categories TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_accepted_categories TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_accepted_categories TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_admin_profiles TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_admin_profiles TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_admin_profiles TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_batch_images TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_batch_images TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_batch_images TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_batch_members TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_batch_members TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_batch_members TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_batches TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_batches TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_batches TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_inventory TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_inventory TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_inventory TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_receipts TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_receipts TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_receipts TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_reservations TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_reservations TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.hub_reservations TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.listings TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.listings TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.listings TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.ngo_listing_road_eligibility TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.ngo_profiles TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.ngo_profiles TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.ngo_profiles TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.operation_failure_events TO service_role;
GRANT REFERENCES, SELECT, TRIGGER ON TABLE public.pickup_route_stops TO anon;
GRANT REFERENCES, SELECT, TRIGGER ON TABLE public.pickup_route_stops TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.pickup_route_stops TO service_role;
GRANT REFERENCES, SELECT, TRIGGER ON TABLE public.pickup_routes TO anon;
GRANT REFERENCES, SELECT, TRIGGER ON TABLE public.pickup_routes TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, UPDATE ON TABLE public.pickup_routes TO service_role;
GRANT REFERENCES, SELECT, TRIGGER ON TABLE public.pickup_tasks TO anon;
GRANT REFERENCES, SELECT, TRIGGER ON TABLE public.pickup_tasks TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.pickup_tasks TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.road_network_coverage TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.road_network_edges TO service_role;
GRANT SELECT, UPDATE, USAGE ON SEQUENCE public.road_network_edges_edge_id_seq TO anon;
GRANT SELECT, UPDATE, USAGE ON SEQUENCE public.road_network_edges_edge_id_seq TO authenticated;
GRANT SELECT, UPDATE, USAGE ON SEQUENCE public.road_network_edges_edge_id_seq TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.road_network_nodes TO service_role;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.user_profiles TO anon;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.user_profiles TO authenticated;
GRANT DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE public.user_profiles TO service_role;
GRANT INSERT, SELECT, UPDATE ON TABLE public.vehicles TO service_role;
GRANT SELECT (has_food_safe_storage) ON TABLE public.community_hubs TO authenticated;
GRANT UPDATE (has_food_safe_storage) ON TABLE public.community_hubs TO authenticated;
GRANT SELECT (has_fragile_shelving) ON TABLE public.community_hubs TO authenticated;
GRANT UPDATE (has_fragile_shelving) ON TABLE public.community_hubs TO authenticated;
GRANT SELECT (has_lockable_storeroom) ON TABLE public.community_hubs TO authenticated;
GRANT UPDATE (has_lockable_storeroom) ON TABLE public.community_hubs TO authenticated;
GRANT SELECT (has_vehicle_access) ON TABLE public.community_hubs TO authenticated;
GRANT UPDATE (has_vehicle_access) ON TABLE public.community_hubs TO authenticated;
GRANT SELECT (hub_id) ON TABLE public.community_hubs TO authenticated;
GRANT SELECT (active_flag) ON TABLE public.donation_categories TO anon;
GRANT SELECT (active_flag) ON TABLE public.donation_categories TO authenticated;
GRANT SELECT (category_id) ON TABLE public.donation_categories TO anon;
GRANT SELECT (category_id) ON TABLE public.donation_categories TO authenticated;
GRANT SELECT (category_name) ON TABLE public.donation_categories TO anon;
GRANT SELECT (category_name) ON TABLE public.donation_categories TO authenticated;
GRANT SELECT (needs_food_safe_storage) ON TABLE public.donation_categories TO anon;
GRANT SELECT (needs_food_safe_storage) ON TABLE public.donation_categories TO authenticated;
GRANT SELECT (needs_fragile_shelving) ON TABLE public.donation_categories TO anon;
GRANT SELECT (needs_fragile_shelving) ON TABLE public.donation_categories TO authenticated;
GRANT SELECT (needs_lockable_storeroom) ON TABLE public.donation_categories TO anon;
GRANT SELECT (needs_lockable_storeroom) ON TABLE public.donation_categories TO authenticated;
GRANT SELECT (needs_vehicle_access) ON TABLE public.donation_categories TO anon;
GRANT SELECT (needs_vehicle_access) ON TABLE public.donation_categories TO authenticated;
REVOKE ALL ON SCHEMA fleet_private FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON SCHEMA resolution_private FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON SCHEMA routing_private FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA public TO PUBLIC;
GRANT USAGE ON SCHEMA public TO geolock_graph_worker;
GRANT USAGE ON SCHEMA public TO geolock_planner;
GRANT USAGE ON SCHEMA public TO geolock_validator;
GRANT USAGE ON SCHEMA public TO geolock_route_resolver;
GRANT EXECUTE ON FUNCTION public.expire_hub_bookings(integer) TO service_role;
DO $maintain$
BEGIN
  IF current_setting('server_version_num')::int >= 170000 THEN
    EXECUTE 'GRANT MAINTAIN ON TABLE public.active_task_route_assignments, public.audit_events, public.claim_leases, public.claim_requests, public.community_hubs, public.coordination_config, public.donation_cancellation_requests, public.donation_categories, public.donation_claims, public.donation_create_requests, public.donation_images, public.donation_items, public.donations, public.donor_profiles, public.hub_accepted_categories, public.hub_admin_profiles, public.hub_batch_images, public.hub_batch_members, public.hub_batches, public.hub_inventory, public.hub_receipts, public.hub_reservations, public.listings, public.ngo_profiles, public.pickup_route_stops, public.pickup_routes, public.pickup_tasks, public.user_profiles TO anon';
    EXECUTE 'GRANT MAINTAIN ON TABLE public.active_task_route_assignments, public.audit_events, public.claim_leases, public.claim_requests, public.community_hubs, public.coordination_config, public.donation_cancellation_requests, public.donation_categories, public.donation_claims, public.donation_create_requests, public.donation_images, public.donation_items, public.donations, public.donor_profiles, public.hub_accepted_categories, public.hub_admin_profiles, public.hub_batch_images, public.hub_batch_members, public.hub_batches, public.hub_inventory, public.hub_receipts, public.hub_reservations, public.listings, public.ngo_profiles, public.pickup_route_stops, public.pickup_routes, public.pickup_tasks, public.user_profiles TO authenticated';
    EXECUTE 'GRANT MAINTAIN ON TABLE public.active_task_route_assignments, public.audit_events, public.claim_cancellation_requests, public.claim_leases, public.claim_reconciliation_cases, public.claim_reconciliation_evidence, public.claim_requests, public.community_hubs, public.coordination_config, public.donation_cancellation_requests, public.donation_categories, public.donation_claims, public.donation_create_requests, public.donation_images, public.donation_items, public.donations, public.donor_profiles, public.hub_accepted_categories, public.hub_admin_profiles, public.hub_batch_images, public.hub_batch_members, public.hub_batches, public.hub_inventory, public.hub_receipts, public.hub_reservations, public.listings, public.ngo_listing_road_eligibility, public.ngo_profiles, public.operation_failure_events, public.pickup_route_stops, public.pickup_routes, public.pickup_tasks, public.road_network_coverage, public.road_network_edges, public.road_network_nodes, public.user_profiles TO service_role';
  END IF;
END $maintain$;

-- Objects added in section 3c (ACLs as on NEW KLSEL)
REVOKE ALL ON SCHEMA handover_private FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE handover_private.config FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.handover_acknowledgements FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE routing_private.matrix_arc_paths FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION handover_private.guard_acknowledgement() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION handover_private.myt(p_at timestamp with time zone) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION handover_private.reason_label(p_reason text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION handover_private.subjects() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.acknowledge_my_handover(p_claim uuid, p_handed_over boolean, p_reason text, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_candidate_geometry(p_candidate uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_claim_references() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_current_pickup_contact(p_route uuid, p_task uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_handover_acknowledgements(p_role text, p_hub uuid, p_subject uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_historical_planning_recovery(p_request uuid, p_snapshot uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_notification_feed(p_role text, p_hub uuid, p_limit integer, p_before_at timestamp with time zone, p_before_id text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_route_geometry(p_route uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.report_my_unsuccessful_pickup(p_claim uuid, p_reason text, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.respond_to_my_handover_dispute(p_claim uuid, p_collected boolean, p_note text, p_request uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.store_routing_matrix_paths(p_matrix uuid, p_paths jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.arc_path_check(p_edges integer[], p_from text, p_to text, p_snapshot text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.claim_pickup_window(p_listing uuid, p_at timestamp with time zone) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.dispatch_untouched(p_obs jsonb, p_dispatch xid8) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.dispatched_observation(p_obs jsonb, p_snap jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.fence_expired_routing_candidate() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.geometry_leg(p_matrix uuid, p_from text, p_to text, p_visible boolean, p_kind text, p_seq integer, p_from_task uuid, p_to_task uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.geometry_status(p_legs jsonb, p_stored boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.guard_reconciliation_report() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.permitted_pickup_interval(p jsonb, p_from timestamp with time zone, p_to timestamp with time zone, p_service numeric, p_household_close time without time zone) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION routing_private.planning_horizon_end(p_cutoff timestamp with time zone, p_body jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.acknowledge_my_handover(p_claim uuid, p_handed_over boolean, p_reason text, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_candidate_geometry(p_candidate uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_claim_references() TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_my_current_pickup_contact(p_route uuid, p_task uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_handover_acknowledgements(p_role text, p_hub uuid, p_subject uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_historical_planning_recovery(p_request uuid, p_snapshot uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_notification_feed(p_role text, p_hub uuid, p_limit integer, p_before_at timestamp with time zone, p_before_id text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_route_geometry(p_route uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.report_my_unsuccessful_pickup(p_claim uuid, p_reason text, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.respond_to_my_handover_dispute(p_claim uuid, p_collected boolean, p_note text, p_request uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.store_routing_matrix_paths(p_matrix uuid, p_paths jsonb) TO geolock_graph_worker;

-- 5. Seed configuration (copied from NEW KLSEL; no personal data)
INSERT INTO public.coordination_config (singleton, geofence_radius_m, donation_direct_min_kg, claim_lease_minutes,
  hub_reservation_minutes, batch_min_donations, batch_max_donations, batch_max_weight_kg, config_version, updated_at)
VALUES (true, 20000, 10.000, 360, 120, 3, 5, 30.000, 'v2.0', '2026-10-18 18:56:53.312553+00');
INSERT INTO public.donation_categories (category_id, category_name, active_flag, needs_food_safe_storage, needs_fragile_shelving, needs_lockable_storeroom, needs_vehicle_access) VALUES ('194513ee-4f24-4d5b-972c-804c418889b6', 'Clothing', true, false, false, false, false);
INSERT INTO public.donation_categories (category_id, category_name, active_flag, needs_food_safe_storage, needs_fragile_shelving, needs_lockable_storeroom, needs_vehicle_access) VALUES ('8c9c1768-e7c8-4bca-8641-692af30229f6', 'Hygiene Products', true, false, false, false, false);
INSERT INTO public.donation_categories (category_id, category_name, active_flag, needs_food_safe_storage, needs_fragile_shelving, needs_lockable_storeroom, needs_vehicle_access) VALUES ('9abeb4f9-2116-4906-8913-75c08f8f6301', 'Household Essentials', true, false, false, false, false);
INSERT INTO public.donation_categories (category_id, category_name, active_flag, needs_food_safe_storage, needs_fragile_shelving, needs_lockable_storeroom, needs_vehicle_access) VALUES ('a04e4b67-b3c5-4299-875a-c3c7146a0e8b', 'School Supplies', true, false, false, false, false);
INSERT INTO public.donation_categories (category_id, category_name, active_flag, needs_food_safe_storage, needs_fragile_shelving, needs_lockable_storeroom, needs_vehicle_access) VALUES ('977fbf03-c3ae-4864-8307-ef2c98f7e7be', 'Food', true, true, false, false, false);
INSERT INTO public.donation_categories (category_id, category_name, active_flag, needs_food_safe_storage, needs_fragile_shelving, needs_lockable_storeroom, needs_vehicle_access) VALUES ('f534bd86-404e-4c03-a983-f3419c5830a4', 'Electronics & Gadgets', true, false, true, true, false);
INSERT INTO public.donation_categories (category_id, category_name, active_flag, needs_food_safe_storage, needs_fragile_shelving, needs_lockable_storeroom, needs_vehicle_access) VALUES ('4dd8daa9-cdf9-459e-be6e-e9f4b130f674', 'Kitchenware', true, false, true, false, false);
INSERT INTO resolution_private.config (singleton, enabled) VALUES (true, true);
INSERT INTO resolution_private.operators (login_name, operator_label, active) VALUES ('geolock_resolution_operator_login', 'GeoLock resolution operator - new project', true);
-- Handover acknowledgement switch (20261202110000). activated_at is the moment THIS database turns
-- the feature on (NEW KLSEL: 2026-12-01 19:38:11 UTC); windows as on NEW KLSEL.
INSERT INTO handover_private.config (singleton, activated_at, ack_window, response_window)
VALUES (true, statement_timestamp(), '24:00:00', '24:00:00');

-- 6. Routing policies (append-only, content-addressed). v3 = v2 + pickup_time_rule
--    (household pickups 09:00-18:00 MYT). v4 = v3 with pickup_time_rule
--    HUB_OPERATING_HOURS_DIRECT_0900_2100 (household pickups 09:00-21:00 MYT; migration
--    20261130140000) and is the active (newest) policy: begin_my_routing_snapshot and
--    claim_pickup_window use the newest row. v1-v3 stay for snapshots and routes that captured them.
INSERT INTO routing_private.policies (policy_id, request_id, body, digest, created_at) VALUES ('80db858b-93e8-4a0a-94e2-dbe14940f0a1', '0b8db479-20c8-4595-9d41-d831650cba93', '{"solver": {"seed": 42, "engine": "OR_TOOLS", "version": "9.15.6755", "workers": 1, "tie_break": "TASK_ID_THEN_VEHICLE_ID", "local_search": "GUIDED_LOCAL_SEARCH", "first_solution": "PATH_CHEAPEST_ARC", "timeout_policy": "VALIDATED_INCUMBENT_ONLY", "time_limit_seconds": 15}, "execution": {"fixed_cost_weight": 1.0, "distance_cost_weight": 1.0, "deterministic_seconds_per_pass": 0.25}, "mandatory": false, "horizon_minutes": 240, "hub_service_minutes": 15, "direct_service_minutes": 10, "dispatch_margin_minutes": 15}'::jsonb, 'b4f97b8c5ec2f41b986ea5a9bcd805cd16877d77c1d99c047c788ba4e81f734c', '2026-10-27 03:23:56.860061+08');
INSERT INTO routing_private.policies (policy_id, request_id, body, digest, created_at) VALUES ('e2b7532f-e3b9-4107-948e-f20f08355b04', '2b1d6e7a-6f5c-4f2e-9a61-5e0f9a7c2002', '{"solver": {"seed": 42, "engine": "OR_TOOLS", "version": "9.15.6755", "workers": 1, "tie_break": "TASK_ID_THEN_VEHICLE_ID", "local_search": "GUIDED_LOCAL_SEARCH", "first_solution": "PATH_CHEAPEST_ARC", "timeout_policy": "VALIDATED_INCUMBENT_ONLY", "time_limit_seconds": 15}, "execution": {"fixed_cost_weight": 1.0, "distance_cost_weight": 1.0, "deterministic_seconds_per_pass": 0.25}, "mandatory": false, "policy_version": "geolock.routing-policy.v2-per-task-lease", "horizon_minutes": 240, "lease_admission": "PER_TASK_SERVICE_COMPLETION", "scenario_contract": "geolock.routing.scenario.v2", "hub_service_minutes": 15, "direct_service_minutes": 10, "dispatch_margin_minutes": 15, "candidate_validity_minutes": 60}'::jsonb, '042003b70b7d355fac866b8426d4214e74115473e1730724ac6f9a20d6bab73e', '2026-11-18 23:34:49.550357+08');
INSERT INTO routing_private.policies (policy_id, request_id, body, digest, created_at) VALUES ('1202cfb7-3943-42c0-8663-89ef520fc3aa', '7a1c2e90-3b4d-4f5e-8a6b-2c9d0e1f2a3b', '{"solver": {"seed": 42, "engine": "OR_TOOLS", "version": "9.15.6755", "workers": 1, "tie_break": "TASK_ID_THEN_VEHICLE_ID", "local_search": "GUIDED_LOCAL_SEARCH", "first_solution": "PATH_CHEAPEST_ARC", "timeout_policy": "VALIDATED_INCUMBENT_ONLY", "time_limit_seconds": 15}, "execution": {"fixed_cost_weight": 1.0, "distance_cost_weight": 1.0, "deterministic_seconds_per_pass": 0.25}, "mandatory": false, "policy_version": "geolock.routing-policy.v3-pickup-hours", "horizon_minutes": 240, "lease_admission": "PER_TASK_SERVICE_COMPLETION", "pickup_time_rule": "HUB_OPERATING_HOURS_DIRECT_0900_1800", "scenario_contract": "geolock.routing.scenario.v2", "hub_service_minutes": 15, "direct_service_minutes": 10, "dispatch_margin_minutes": 15, "candidate_validity_minutes": 60}'::jsonb, '7ab3eaf8fd78170747ffbaa1dbd36c1862770819fae2f37ecd75327321374e96', '2026-11-28 19:29:19.782684+00');
INSERT INTO routing_private.policies (policy_id, request_id, body, digest, created_at) VALUES ('0716ee28-8e69-414c-a49d-f4b47c24912d', '4522725d-8a45-4422-87c1-0ae90cdcdd49', '{"solver": {"seed": 42, "engine": "OR_TOOLS", "version": "9.15.6755", "workers": 1, "tie_break": "TASK_ID_THEN_VEHICLE_ID", "local_search": "GUIDED_LOCAL_SEARCH", "first_solution": "PATH_CHEAPEST_ARC", "timeout_policy": "VALIDATED_INCUMBENT_ONLY", "time_limit_seconds": 15}, "execution": {"fixed_cost_weight": 1.0, "distance_cost_weight": 1.0, "deterministic_seconds_per_pass": 0.25}, "mandatory": false, "policy_version": "geolock.routing-policy.v4-household-2100", "horizon_minutes": 240, "lease_admission": "PER_TASK_SERVICE_COMPLETION", "pickup_time_rule": "HUB_OPERATING_HOURS_DIRECT_0900_2100", "scenario_contract": "geolock.routing.scenario.v2", "hub_service_minutes": 15, "direct_service_minutes": 10, "dispatch_margin_minutes": 15, "candidate_validity_minutes": 60}', 'c83f164658bad85d44ebdba891599c6d08d44a93be858695ec2f8e6687ef371c', '2026-11-30 11:01:56.311356+00');
DO $chk$ BEGIN
  IF EXISTS (SELECT 1 FROM routing_private.policies WHERE digest IS DISTINCT FROM routing_private.hash(body)) THEN
    RAISE EXCEPTION 'POLICY_DIGEST_MISMATCH'; END IF;
  IF (SELECT count(*) FROM routing_private.policies) <> 4 THEN RAISE EXCEPTION 'POLICY_SET_INCOMPLETE'; END IF;
  IF (SELECT policy_id FROM routing_private.policies ORDER BY created_at DESC, policy_id LIMIT 1)
     IS DISTINCT FROM '0716ee28-8e69-414c-a49d-f4b47c24912d'::uuid
     OR (SELECT body->>'pickup_time_rule' FROM routing_private.policies ORDER BY created_at DESC, policy_id LIMIT 1)
     IS DISTINCT FROM 'HUB_OPERATING_HOURS_DIRECT_0900_2100' THEN RAISE EXCEPTION 'V4_POLICY_NOT_ACTIVE'; END IF;
END $chk$;

-- 7. Storage: private donation-image bucket and its policies (objects are not copied)
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('geolock-donation-images', 'geolock-donation-images', false, 5242880, ARRAY['image/jpeg','image/png','image/webp'])
ON CONFLICT (id) DO NOTHING;
DROP POLICY IF EXISTS geolock_batch_image_owner_insert ON storage.objects;
CREATE POLICY geolock_batch_image_owner_insert ON storage.objects AS PERMISSIVE FOR INSERT TO authenticated WITH CHECK (public.geolock_storage_can_upload_batch_image(bucket_id, name, metadata));
DROP POLICY IF EXISTS geolock_donation_image_owner_insert ON storage.objects;
CREATE POLICY geolock_donation_image_owner_insert ON storage.objects AS PERMISSIVE FOR INSERT TO authenticated WITH CHECK (public.geolock_storage_can_upload_donation_image(bucket_id, name, metadata));
DROP POLICY IF EXISTS geolock_donation_images_anon_delete_guard ON storage.objects;
CREATE POLICY geolock_donation_images_anon_delete_guard ON storage.objects AS RESTRICTIVE FOR DELETE TO anon USING ((bucket_id <> 'geolock-donation-images'::text));
DROP POLICY IF EXISTS geolock_donation_images_anon_insert_guard ON storage.objects;
CREATE POLICY geolock_donation_images_anon_insert_guard ON storage.objects AS RESTRICTIVE FOR INSERT TO anon WITH CHECK ((bucket_id <> 'geolock-donation-images'::text));
DROP POLICY IF EXISTS geolock_donation_images_anon_select_guard ON storage.objects;
CREATE POLICY geolock_donation_images_anon_select_guard ON storage.objects AS RESTRICTIVE FOR SELECT TO anon USING ((bucket_id <> 'geolock-donation-images'::text));
DROP POLICY IF EXISTS geolock_donation_images_anon_update_guard ON storage.objects;
CREATE POLICY geolock_donation_images_anon_update_guard ON storage.objects AS RESTRICTIVE FOR UPDATE TO anon USING ((bucket_id <> 'geolock-donation-images'::text)) WITH CHECK ((bucket_id <> 'geolock-donation-images'::text));
DROP POLICY IF EXISTS geolock_donation_images_authenticated_delete_guard ON storage.objects;
CREATE POLICY geolock_donation_images_authenticated_delete_guard ON storage.objects AS RESTRICTIVE FOR DELETE TO authenticated USING (((bucket_id <> 'geolock-donation-images'::text) OR public.geolock_storage_can_delete_unattached_image(bucket_id, name)));
DROP POLICY IF EXISTS geolock_donation_images_authenticated_insert_guard ON storage.objects;
CREATE POLICY geolock_donation_images_authenticated_insert_guard ON storage.objects AS RESTRICTIVE FOR INSERT TO authenticated WITH CHECK (((bucket_id <> 'geolock-donation-images'::text) OR public.geolock_storage_can_upload_donation_image(bucket_id, name, metadata) OR public.geolock_storage_can_upload_batch_image(bucket_id, name, metadata)));
DROP POLICY IF EXISTS geolock_donation_images_authenticated_select ON storage.objects;
CREATE POLICY geolock_donation_images_authenticated_select ON storage.objects AS PERMISSIVE FOR SELECT TO authenticated USING (((bucket_id = 'geolock-donation-images'::text) AND public.geolock_storage_can_read_image(bucket_id, name)));
DROP POLICY IF EXISTS geolock_donation_images_authenticated_select_guard ON storage.objects;
CREATE POLICY geolock_donation_images_authenticated_select_guard ON storage.objects AS RESTRICTIVE FOR SELECT TO authenticated USING (((bucket_id <> 'geolock-donation-images'::text) OR public.geolock_storage_can_read_image(bucket_id, name)));
DROP POLICY IF EXISTS geolock_donation_images_authenticated_update_guard ON storage.objects;
CREATE POLICY geolock_donation_images_authenticated_update_guard ON storage.objects AS RESTRICTIVE FOR UPDATE TO authenticated USING ((bucket_id <> 'geolock-donation-images'::text)) WITH CHECK ((bucket_id <> 'geolock-donation-images'::text));
DROP POLICY IF EXISTS geolock_unattached_batch_image_delete ON storage.objects;
CREATE POLICY geolock_unattached_batch_image_delete ON storage.objects AS PERMISSIVE FOR DELETE TO authenticated USING (public.geolock_storage_can_delete_unattached_image(bucket_id, name));
DROP POLICY IF EXISTS geolock_unattached_donation_image_delete ON storage.objects;
CREATE POLICY geolock_unattached_donation_image_delete ON storage.objects AS PERMISSIVE FOR DELETE TO authenticated USING (public.geolock_storage_can_delete_unattached_image(bucket_id, name));

-- 8. Scheduled jobs (pg_cron), as active on NEW KLSEL
SELECT cron.schedule('geolock-ngo-eligibility-refresh', '* * * * *', $c$set statement_timeout = '10min'; select public.process_ngo_eligibility_refresh_jobs();$c$);
SELECT cron.schedule('geolock-listing-eligibility-refresh', '* * * * *', $c$set statement_timeout = '10min'; select public.process_listing_eligibility_refresh_jobs();$c$);
SELECT cron.schedule('geolock-expired-claim-recovery', '* * * * *', $c$set lock_timeout = '5s'; set statement_timeout = '50s'; select public.recover_expired_claims(1);$c$);
SELECT cron.schedule('geolock-hub-booking-expiry', '* * * * *', $c$set lock_timeout = '5s'; set statement_timeout = '50s'; select public.expire_hub_bookings(200);$c$);

COMMIT;

-- =====================================================================================
-- 9. POST-SETUP TEMPLATE (run only AFTER the road network is imported and the graph frozen).
--    Binds claim eligibility to YOUR frozen graph. Replace the <...> values with your row in
--    routing_private.graphs. Below, the values are NEW KLSEL's (verified: this exact body
--    reproduces the NEW KLSEL catalog fingerprint):
--      snapshot OSM-OPS-20261018-KLSEL, graph 19c44bd2-8871-4eca-bf6b-4262f1bf766d,
--      digest 6b62b3654312587e00461a21d9aafe93272d301f39dd644f5011b1afae9edc32, 205524 nodes, 454178 edges.
--
-- CREATE OR REPLACE FUNCTION routing_private.claim_eligibility_search_radius(p_snapshot text, p_radius integer)
--  RETURNS double precision LANGUAGE sql STABLE SET search_path TO 'pg_catalog', 'pg_temp'
-- AS $function$
--   SELECT p_radius::double precision * 1.02
--   WHERE p_radius = 20000 AND p_snapshot = '<snapshot id>'
--     AND EXISTS (
--       SELECT 1 FROM routing_private.graphs g
--       WHERE g.coverage_snapshot = p_snapshot
--         AND g.graph_id = '<graph uuid>'::uuid
--         AND g.content_digest = '<content digest>'
--         AND (g.node_count,g.edge_count) = (<nodes>,<edges>)
--     )
-- $function$;
--   (CREATE OR REPLACE keeps the existing owner-only EXECUTE grant.)
-- =====================================================================================
