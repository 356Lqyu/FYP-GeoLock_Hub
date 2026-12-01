-- GeoLock Hub: short donation / hub-batch references for the NGO's own claims
-- (local implementation, not deployed). Additive read only.
--
-- get_my_claim_cards_v2 (My Claims) carries claim_id and listing_id but no donation or
-- batch identifier, so the app cannot show the DN-/HB- reference it shows elsewhere.
-- This read returns, for the caller's own claims only, the claim's listing and either
-- its donation_id (household) or its batch_id (hub batch). Same access rule as
-- get_my_claim_cards_v2: an active NGO, own claims, any claim status. No addresses,
-- coordinates, donor data or descriptions. Nothing existing is changed.
-- Rollback: DROP FUNCTION public.get_my_claim_references();
BEGIN;

DO $guard$
BEGIN
  IF to_regprocedure('public.get_my_claim_references()') IS NOT NULL THEN
    RAISE EXCEPTION 'MY_CLAIM_REFERENCES_ALREADY_APPLIED';
  END IF;
END $guard$;

CREATE FUNCTION public.get_my_claim_references()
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

REVOKE ALL ON FUNCTION public.get_my_claim_references() FROM PUBLIC;
DO $g$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN
    REVOKE ALL ON FUNCTION public.get_my_claim_references() FROM anon;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN
    GRANT EXECUTE ON FUNCTION public.get_my_claim_references() TO authenticated;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN
    GRANT EXECUTE ON FUNCTION public.get_my_claim_references() TO service_role;
  END IF;
END $g$;

COMMIT;
