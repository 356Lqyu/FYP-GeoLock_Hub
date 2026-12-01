-- GeoLock Hub: claim-time pickup-window feasibility (local implementation, not deployed).
--
-- claim_listing refuses a claim with reason_code PICKUP_WINDOW_UNAVAILABLE (outcome
-- INELIGIBLE) when no permitted pickup can finish before the lease the claim would get.
-- The refusal is an ordinary terminal claim result: no claim, lease, pickup task or
-- donation transition is written; the claim request and a REJECTED CLAIM_ATTEMPT audit
-- event are recorded exactly as for the other rejection reasons, so replaying the same
-- request ID returns the same refusal. Existing claims, leases, recovery,
-- reconciliation, the six-hour lease, routing policy v3, the planner, the validator and
-- Start Route are unchanged.
--
-- Changes: one new function, routing_private.claim_pickup_window(uuid, timestamptz);
-- public.claim_listing gains one rejection branch and maps it to INELIGIBLE.
-- Rollback: supabase/tests/claim_pickup_window/20261130100000_claim_pickup_window.rollback.sql
BEGIN;

DO $guard$
BEGIN
  IF to_regprocedure('routing_private.claim_pickup_window(uuid,timestamptz)') IS NOT NULL THEN
    RAISE EXCEPTION 'CLAIM_PICKUP_WINDOW_ALREADY_APPLIED';
  END IF;
  -- The deployed bodies this migration was reviewed against (CR characters removed, as
  -- NEW KLSEL stores them with CRLF line ends).
  IF md5(replace((SELECT prosrc FROM pg_proc WHERE oid='public.claim_listing(uuid,uuid)'::regprocedure),chr(13),''))
       <> 'c8d324772b12c843fba231e7ea733914'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.task_window(jsonb,timestamptz,jsonb)'::regprocedure),chr(13),''))
       <> '3caefd2ac7388808a3f02cd43c0d3f8a'
  OR md5(replace((SELECT prosrc FROM pg_proc WHERE oid='routing_private.permitted_pickup_interval(jsonb,timestamptz,timestamptz,numeric)'::regprocedure),chr(13),''))
       <> '86afa79a0168b3bfda18fe01121ff410' THEN
    RAISE EXCEPTION 'CLAIM_PICKUP_WINDOW_UNEXPECTED_BASE: claim_listing, task_window or permitted_pickup_interval differs from the reviewed version';
  END IF;
  IF (SELECT body->>'pickup_time_rule' FROM routing_private.policies ORDER BY created_at DESC,policy_id LIMIT 1)
     IS DISTINCT FROM 'HUB_OPERATING_HOURS_DIRECT_0900_1800' THEN
    RAISE EXCEPTION 'CLAIM_PICKUP_WINDOW_V3_POLICY_NOT_ACTIVE';
  END IF;
END $guard$;

CREATE FUNCTION routing_private.claim_pickup_window(p_listing uuid, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET "TimeZone" TO 'UTC'
 SET extra_float_digits TO '0'
AS $$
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
END $$;

REVOKE ALL ON FUNCTION routing_private.claim_pickup_window(uuid,timestamptz) FROM PUBLIC;
DO $r$ DECLARE r text; BEGIN
 FOREACH r IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname=r) THEN
   EXECUTE format('REVOKE ALL ON FUNCTION routing_private.claim_pickup_window(uuid,timestamptz) FROM %I',r);
  END IF;
 END LOOP;
END $r$;

CREATE OR REPLACE FUNCTION public.claim_listing(p_listing uuid, p_request uuid) RETURNS jsonb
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

DO $check$
BEGIN
  IF NOT has_function_privilege('authenticated','public.claim_listing(uuid,uuid)','EXECUTE')
  OR has_function_privilege('authenticated','routing_private.claim_pickup_window(uuid,timestamptz)','EXECUTE')
  OR has_function_privilege('anon','routing_private.claim_pickup_window(uuid,timestamptz)','EXECUTE') THEN
    RAISE EXCEPTION 'CLAIM_PICKUP_WINDOW_GRANTS_UNEXPECTED';
  END IF;
END $check$;

COMMIT;
