"""Phase 3 terminal historical-recovery outcomes, in a fresh loopback PostgreSQL.

Never reuses a DSN and never connects to Supabase. Part 1 checks, statically,
that the consolidated setup SQL still contains the authorisation guards the
proof relies on. Part 2 runs the 20261201 migration, then the 20261203
migration, against isolated fixtures (including concurrent writers), then the
rollback.

The fixture `fixture.authorize` reproduces ONLY the guards of
public.authorize_my_routing_candidate that Part 1 pins: the same NGO advisory
lock, a digest-matched validation, and departure <= cutoff + horizon_minutes.
"""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import socket
import subprocess
from tempfile import TemporaryDirectory
import time
from uuid import UUID, uuid5


SUPABASE = Path(__file__).resolve().parents[1]
BASE = "20261201100000_historical_planning_recovery.sql"
NAME = "20261203100000_historical_planning_recovery_terminal.sql"
ENV = {key: value for key, value in os.environ.items() if not key.upper().startswith("PG")}
BINDIR = Path(subprocess.check_output(["pg_config", "--bindir"], text=True, env=ENV).strip())


def program(name, *args, **options):
    return subprocess.run([str(BINDIR / name), *map(str, args)], encoding="utf-8",
                          timeout=30, env=ENV, **options)


def identifier(number):
    return str(UUID(int=number))


def function_body(sql, signature):
    match = re.search(rf"^CREATE FUNCTION {re.escape(signature)}\(.*?^\s*(?:AS )?\$\$.*?\$\$;", sql, re.M | re.S)
    assert match is not None, signature
    return match.group(0)


def static_contract():
    """The proof's premises, pinned to the consolidated setup SQL."""
    setup = (SUPABASE / "GeoLock_Hub_Complete_Setup.sql").read_text(encoding="utf-8").replace("\r\n", "\n")
    inner = function_body(setup, "public.authorize_my_routing_candidate")
    for needle in (
        "PERFORM routing_private.actor_lock(ngo);",
        "IF NOT EXISTS(SELECT 1 FROM routing_private.validations WHERE candidate_id=c.candidate_id AND candidate_digest=c.digest)",
        "cutoff_end:=s.cutoff+make_interval(secs=>((policy->>'horizon_minutes')::numeric*60)::double precision);",
        "IF NOT automatic_departure AND (p_depart_at<clock_timestamp() OR p_depart_at>cutoff_end) THEN RAISE EXCEPTION 'INVALID_DEPARTURE'; END IF;",
        "p_depart_at:=clock_timestamp();\n  IF p_depart_at>cutoff_end THEN RAISE EXCEPTION 'INVALID_DEPARTURE'; END IF;",
    ):
        assert needle in inner, needle
    # The departure checks run before the first route row is written.
    assert inner.index("INVALID_DEPARTURE'; END IF;\n END IF;") < inner.index("INSERT INTO public.pickup_routes")
    actor = function_body(setup, "routing_private.actor_lock")
    assert "pg_advisory_xact_lock(hashtextextended('routing-ngo:'||p_ngo::text,0))" in actor
    assert "IF current_setting('transaction_isolation')<>'read committed'" in actor
    wrapper = function_body(setup, "public.authorize_and_start_my_route")
    assert "PERFORM routing_private.actor_lock(ngo);" in wrapper
    assert "auth_receipt := public.authorize_my_routing_candidate(inner_request, p_candidate, NULL);" in wrapper
    # Inner authorisation is not callable by clients; the wrapper is.
    assert re.search(r"REVOKE ALL ON FUNCTION public\.authorize_my_routing_candidate\(.*?FROM PUBLIC, anon, authenticated, service_role;", setup)
    assert not re.search(r"GRANT [^;]*ON FUNCTION public\.authorize_my_routing_candidate\(", setup)
    assert "GRANT EXECUTE ON FUNCTION public.authorize_and_start_my_route(p_request uuid, p_candidate uuid) TO authenticated;" in setup
    # Routes and bindings are written in exactly one place: the inner authorisation.
    for table in ("public.pickup_routes", "routing_private.bindings"):
        writers = [m.start() for m in re.finditer(rf"INSERT INTO {re.escape(table)}\b", setup)]
        assert len(writers) == 1 and inner in setup and setup.index(inner) < writers[0] < setup.index(inner) + len(inner), table
        for migration in sorted((SUPABASE / "migrations").glob("2026*.sql")):
            assert not re.search(rf"INSERT INTO {re.escape(table)}\b", migration.read_text(encoding="utf-8")), migration.name
    grants = re.findall(r"GRANT ([^;]*) ON TABLE public\.pickup_routes TO (anon|authenticated);", setup)
    assert grants and all("INSERT" not in privileges for privileges, _ in grants)
    assert "REVOKE ALL ON TABLE routing_private.bindings FROM PUBLIC, anon, authenticated, service_role;" in setup
    # Snapshot cutoff and policy body are immutable after insertion.
    guard = function_body(setup, "routing_private.snapshot_guard")
    assert "(to_jsonb(NEW)-'matrix_id'-'sealed_at') IS DISTINCT FROM (to_jsonb(OLD)-'matrix_id'-'sealed_at')" in guard
    assert "CREATE TRIGGER snapshot_seal_guard BEFORE DELETE OR UPDATE ON routing_private.snapshots" in setup
    # Validations are written only by the validator worker's attestation.
    assert len(re.findall(r"INSERT INTO routing_private\.validations\b", setup)) == 1
    print("PASS static: inner authorisation lock, attestation, horizon departure bound, ACL and single route writer")


def exercise(sql):
    owner, other = identifier(1), identifier(2)
    matrix = identifier(3)
    baseline = (SUPABASE / "GeoLock_Hub_Complete_Setup.sql").read_text(encoding="utf-8")
    submit = re.search(r"^CREATE FUNCTION public\.submit_routing_candidate\(.*?\$\$;", baseline, re.M | re.S)
    assert submit is not None
    sql(f"""
      CREATE ROLE anon;
      CREATE ROLE authenticated;
      CREATE ROLE service_role;
      CREATE ROLE geolock_planner;
      CREATE ROLE geolock_validator;
      CREATE SCHEMA auth;
      CREATE SCHEMA extensions;
      CREATE SCHEMA routing_private;
      CREATE SCHEMA fixture;
      CREATE EXTENSION "uuid-ossp" WITH SCHEMA extensions;
      CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
        SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
      $$;
      CREATE TABLE public.ngo_profiles (user_id uuid, active_flag bool, role text);
      CREATE TABLE public.user_profiles (user_id uuid, role text);
      INSERT INTO public.ngo_profiles VALUES ('{owner}',true,'NGO'), ('{other}',true,'NGO');
      INSERT INTO public.user_profiles VALUES ('{owner}','NGO'), ('{other}','NGO');
      CREATE TABLE routing_private.matrices (matrix_id uuid PRIMARY KEY);
      INSERT INTO routing_private.matrices VALUES ('{matrix}');
      CREATE TABLE routing_private.snapshots (snapshot_id uuid PRIMARY KEY, request_id uuid,
        ngo_id uuid, cutoff timestamptz, body jsonb, sealed_at timestamptz, matrix_id uuid);
      CREATE TABLE routing_private.candidates (candidate_id uuid DEFAULT gen_random_uuid(),
        snapshot_id uuid, request_id uuid UNIQUE, body jsonb, digest text);
      CREATE TABLE routing_private.validations (candidate_id uuid, candidate_digest text);
      CREATE TABLE routing_private.bindings (route_id uuid, ngo_id uuid, candidate_id uuid);
      CREATE TABLE routing_private.requests (ngo_id uuid, request_id uuid, operation text, result jsonb);
      CREATE TABLE public.pickup_routes (route_id uuid, ngo_user_id uuid, matrix_id text, validation_reference text);
      CREATE FUNCTION routing_private.worker(text) RETURNS void LANGUAGE plpgsql AS $$
        BEGIN IF current_setting('role') <> $1 THEN RAISE EXCEPTION 'FIXTURE_WRONG_ROLE'; END IF; END $$;
      CREATE FUNCTION routing_private.hash(jsonb) RETURNS text LANGUAGE sql AS $$ SELECT md5($1::text) $$;
      {submit.group()}
      REVOKE EXECUTE ON FUNCTION public.submit_routing_candidate(uuid,uuid,jsonb) FROM PUBLIC;
      GRANT EXECUTE ON FUNCTION public.submit_routing_candidate(uuid,uuid,jsonb) TO geolock_planner;
      -- Guards of public.authorize_my_routing_candidate pinned by static_contract().
      CREATE FUNCTION fixture.authorize(p_candidate uuid) RETURNS uuid LANGUAGE plpgsql AS $$
      DECLARE c routing_private.candidates%rowtype; s routing_private.snapshots%rowtype;
              cutoff_end timestamptz; depart timestamptz; rid uuid := gen_random_uuid();
      BEGIN
        SELECT * INTO STRICT c FROM routing_private.candidates WHERE candidate_id = p_candidate;
        SELECT * INTO STRICT s FROM routing_private.snapshots WHERE snapshot_id = c.snapshot_id;
        PERFORM pg_advisory_xact_lock(hashtextextended('routing-ngo:' || s.ngo_id::text, 0));
        IF NOT EXISTS (SELECT 1 FROM routing_private.validations
                       WHERE candidate_id = c.candidate_id AND candidate_digest = c.digest)
        THEN RAISE EXCEPTION 'VALIDATED_FEASIBLE_PLAN_REQUIRED'; END IF;
        cutoff_end := s.cutoff + make_interval(secs => ((s.body->'policy'->>'horizon_minutes')::numeric * 60)::double precision);
        depart := clock_timestamp();
        IF depart > cutoff_end THEN RAISE EXCEPTION 'INVALID_DEPARTURE'; END IF;
        INSERT INTO routing_private.bindings VALUES (rid, s.ngo_id, c.candidate_id);
        INSERT INTO public.pickup_routes VALUES (rid, s.ngo_id, s.matrix_id::text, c.candidate_id::text);
        RETURN rid;
      END $$;
    """)
    # NEW KLSEL holds the 20261201 bodies with CRLF line endings; install them the same way.
    sql((SUPABASE / "migrations" / BASE).read_text(encoding="utf-8").replace("\r\n", "\n").replace("\n", "\r\n"))

    def planning_request(snapshot):
        return str(uuid5(UUID(snapshot), "fixture-planning-request"))

    def snapshot_row(snapshot, offset, minutes="240", sealed=True, ngo=owner):
        sealed_at = "clock_timestamp()" if sealed else "NULL"
        matrix_id = "'" + matrix_of(snapshot) + "'" if sealed else "NULL"
        sql(f"""
          INSERT INTO routing_private.snapshots VALUES
            ('{snapshot}','{planning_request(snapshot)}','{ngo}',clock_timestamp() - interval '{offset}',
             '{{"policy":{{"horizon_minutes":{minutes}}}}}'::jsonb,{sealed_at},{matrix_id});
        """)

    def matrix_of(snapshot):
        # One matrix per snapshot, as in production (routes are correlated by matrix).
        value = str(uuid5(UUID(snapshot), "fixture-matrix"))
        sql(f"INSERT INTO routing_private.matrices VALUES ('{value}') ON CONFLICT DO NOTHING;")
        return value

    def seal(snapshot):
        return (f"UPDATE routing_private.snapshots SET sealed_at = clock_timestamp(), "
                f"matrix_id = '{matrix_of(snapshot)}' WHERE snapshot_id = '{snapshot}';")

    def candidate_sql(snapshot, request, payload="{}"):
        return f"SELECT public.submit_routing_candidate('{request}','{snapshot}','{payload}') ->> 'candidate_id';"

    def attest(candidate, digest="digest"):
        expression = "digest" if digest == "digest" else f"'{digest}'"
        sql(f"INSERT INTO routing_private.validations "
            f"SELECT candidate_id, {expression} FROM routing_private.candidates WHERE candidate_id = '{candidate}';")

    def wait_for_lock(key, worker):
        deadline = time.monotonic() + 5
        while sql(f"""SELECT EXISTS (SELECT FROM pg_locks WHERE locktype='advisory'
            AND granted AND objsubid=1 AND classid::bigint=(({key} >> 32) & 4294967295::bigint)
            AND objid::bigint=({key} & 4294967295::bigint));""") != "t":
            assert not worker.done() and time.monotonic() < deadline
            time.sleep(0.05)

    def outcome(snapshot, ngo=owner, isolation="READ COMMITTED", request=None, error=None):
        result = sql(f"""
          BEGIN ISOLATION LEVEL {isolation} READ ONLY;
          SET LOCAL ROLE authenticated;
          SET LOCAL "request.jwt.claim.sub" TO '{ngo}';
          SELECT public.get_my_historical_planning_recovery('{request or planning_request(snapshot)}','{snapshot}');
          ROLLBACK;
        """, error=error)
        return json.loads(result) if error is None else None

    def wait_past(snapshot):
        while sql(f"SELECT clock_timestamp() > routing_private.planning_horizon_end(cutoff, body) "
                  f"FROM routing_private.snapshots WHERE snapshot_id = '{snapshot}';") != "t":
            time.sleep(0.1)

    def counts():
        return sql("SELECT (SELECT count(*) FROM routing_private.candidates) || '/' || "
                   "(SELECT count(*) FROM routing_private.validations) || '/' || "
                   "(SELECT count(*) FROM routing_private.bindings) || '/' || "
                   "(SELECT count(*) FROM public.pickup_routes) || '/' || "
                   "(SELECT count(*) FROM routing_private.requests) || '/' || "
                   "(SELECT count(*) FROM routing_private.snapshots);")

    # --- Fixtures created under the 20261201 behaviour -------------------------------------------------
    unsealed_old = identifier(20)        # planner/graph password wrong: never sealed, long expired
    unsealed_fresh = identifier(21)      # still inside its horizon
    unattested = identifier(22)          # validator password wrong: candidate, no validation
    attested = identifier(23)
    wrong_digest = identifier(24)
    routed = identifier(25)
    receipted = identifier(26)
    bad_horizon = identifier(27)
    other_ngo = identifier(28)
    for snapshot in (unattested, attested, wrong_digest, routed, receipted):
        snapshot_row(snapshot, "0 seconds", minutes="0.05")      # 3-second horizon
    candidate = {}
    for number, snapshot in enumerate((unattested, attested, wrong_digest, routed, receipted), start=40):
        candidate[snapshot] = sql(f"SET ROLE geolock_planner; {candidate_sql(snapshot, identifier(number))}")
    attest(candidate[attested])
    attest(candidate[wrong_digest], digest="not-the-candidate-digest")
    attest(candidate[routed])
    route = sql(f"SELECT fixture.authorize('{candidate[routed]}');")   # authorised in time
    sql(f"INSERT INTO routing_private.requests VALUES ('{owner}','{identifier(60)}','AUTHORIZE_START',"
        f" jsonb_build_object('candidate_id','{candidate[receipted]}'));")
    snapshot_row(unsealed_old, "5 hours", sealed=False)
    snapshot_row(unsealed_fresh, "5 minutes", sealed=False)
    snapshot_row(bad_horizon, "5 hours", minutes="2000", sealed=False)
    snapshot_row(other_ngo, "5 hours", sealed=False, ngo=other)
    for snapshot in (unattested, attested, wrong_digest, routed, receipted):
        wait_past(snapshot)

    before = {s: outcome(s)["outcome"] for s in (unsealed_old, unsealed_fresh, unattested, attested,
                                                  wrong_digest, routed, receipted, bad_horizon)}
    assert before == {unsealed_old: "UNCONFIRMED", unsealed_fresh: "UNCONFIRMED", unattested: "CANDIDATE_EXISTS",
                      attested: "CANDIDATE_EXISTS", wrong_digest: "CANDIDATE_EXISTS", routed: "COMMITTED_ROUTE",
                      receipted: "UNCONFIRMED", bad_horizon: "UNCONFIRMED"}, before
    print("PASS 20261201 baseline: unsealed and unattested requests are permanently non-terminal")

    # --- Apply Phase 3 ---------------------------------------------------------------------------------
    acl_before = sql("SELECT proacl::text || '|' || prosecdef || '|' || pg_get_userbyid(proowner) FROM pg_proc "
                     "WHERE oid = 'public.get_my_historical_planning_recovery(uuid,uuid)'::regprocedure;")
    migration = (SUPABASE / "migrations" / NAME).read_text(encoding="utf-8")
    body_md5 = ("SELECT md5(replace(prosrc, E'\\r', '')) FROM pg_proc "
                "WHERE oid = 'public.get_my_historical_planning_recovery(uuid,uuid)'::regprocedure;")
    assert sql(body_md5) == "dc0fe3efb3bc143a2d0ab6e125fa2d54"
    sql(migration)
    assert sql(body_md5) == "638669c78e8362ea2bbc8a31569a01ad"
    # Re-applying is refused by the preflight guard and changes nothing.
    sql(migration, error="PHASE3_BASE_MISMATCH")
    assert sql(body_md5) == "638669c78e8362ea2bbc8a31569a01ad"
    assert sql("SELECT proacl::text || '|' || prosecdef || '|' || pg_get_userbyid(proowner) FROM pg_proc "
               "WHERE oid = 'public.get_my_historical_planning_recovery(uuid,uuid)'::regprocedure;") == acl_before
    assert sql("SELECT tgenabled FROM pg_trigger WHERE tgname = 'fence_expired_routing_candidate';") == "A"
    sql(f"SET ROLE anon; SELECT public.get_my_historical_planning_recovery('{planning_request(unsealed_old)}','{unsealed_old}');",
        error="permission denied")
    print("PASS migration guard/post-check, CRLF base, owner, SECURITY DEFINER, ACL and the candidate fence")

    # P3-1: expired unsealed snapshot.
    state = counts()
    first = outcome(unsealed_old)
    assert first["outcome"] == "EXPIRED_NO_COMMIT"
    assert [first[k] for k in ("candidate_ids", "attested_candidate_ids", "route_ids", "receipt_request_ids")] == [[], [], [], []]
    assert outcome(unsealed_old)["outcome"] == "EXPIRED_NO_COMMIT" and counts() == state      # repeated, read-only
    assert outcome(unsealed_fresh)["outcome"] == "UNCONFIRMED"
    assert outcome(bad_horizon)["outcome"] == "UNCONFIRMED"
    assert outcome(unsealed_old, isolation="REPEATABLE READ")["outcome"] == "UNCONFIRMED"
    outcome(unsealed_old, ngo=other, error="HISTORICAL_PLANNING_UNAVAILABLE")
    outcome(other_ngo, ngo=owner, error="HISTORICAL_PLANNING_UNAVAILABLE")
    outcome(unsealed_old, request=identifier(99), error="HISTORICAL_PLANNING_UNAVAILABLE")
    assert outcome(other_ngo, ngo=other)["outcome"] == "EXPIRED_NO_COMMIT"
    # Even if it is sealed late, no candidate can be written after the horizon.
    sql(seal(unsealed_old))
    sql(f"SET ROLE geolock_planner; {candidate_sql(unsealed_old, identifier(61))}", error="SNAPSHOT_EXPIRED")
    assert outcome(unsealed_old)["outcome"] == "EXPIRED_NO_COMMIT"
    sql("ALTER TABLE routing_private.candidates DISABLE TRIGGER fence_expired_routing_candidate;")
    assert outcome(unsealed_old)["outcome"] == "UNCONFIRMED"
    sql("ALTER TABLE routing_private.candidates ENABLE ALWAYS TRIGGER fence_expired_routing_candidate;")
    print("PASS P3-1 expired unsealed snapshot: terminal, repeatable, read-only, owner-scoped, fenced")

    # P3-2: expired unattested candidate.
    proof = outcome(unattested)
    assert proof["outcome"] == "EXPIRED_UNATTESTED", proof
    assert proof["candidate_ids"] == [candidate[unattested]] and proof["attested_candidate_ids"] == []
    assert proof["route_ids"] == [] and proof["receipt_request_ids"] == []
    assert outcome(unattested)["outcome"] == "EXPIRED_UNATTESTED" and counts() == state
    assert outcome(unattested, isolation="REPEATABLE READ")["outcome"] == "UNCONFIRMED"
    outcome(unattested, ngo=other, error="HISTORICAL_PLANNING_UNAVAILABLE")
    assert outcome(attested)["outcome"] == "CANDIDATE_EXISTS"
    assert outcome(wrong_digest)["outcome"] == "CANDIDATE_EXISTS"
    assert outcome(routed)["outcome"] == "COMMITTED_ROUTE" and outcome(routed)["route_ids"] == [route]
    assert outcome(receipted)["outcome"] == "UNCONFIRMED"
    # A late attestation flips the outcome back and still cannot authorise.
    sql(f"SELECT fixture.authorize('{candidate[attested]}');", error="INVALID_DEPARTURE")
    late = identifier(29)
    snapshot_row(late, "0 seconds", minutes="0.05")
    late_candidate = sql(f"SET ROLE geolock_planner; {candidate_sql(late, identifier(62))}")
    wait_past(late)
    assert outcome(late)["outcome"] == "EXPIRED_UNATTESTED"
    attest(late_candidate)
    assert outcome(late)["outcome"] == "CANDIDATE_EXISTS"
    sql(f"SELECT fixture.authorize('{late_candidate}');", error="INVALID_DEPARTURE")
    assert outcome(late)["outcome"] == "CANDIDATE_EXISTS"
    sql("ALTER TABLE routing_private.candidates DISABLE TRIGGER fence_expired_routing_candidate;")
    assert outcome(unattested)["outcome"] == "CANDIDATE_EXISTS"
    sql("ALTER TABLE routing_private.candidates ENABLE ALWAYS TRIGGER fence_expired_routing_candidate;")
    print("PASS P3-2 expired unattested candidate; validation, attestation, route and receipt keep it non-terminal")

    # Races: authorisation holds the NGO lock; candidate insertion holds the snapshot lock.
    ngo_lock = f"hashtextextended('routing-ngo:{owner}',0)"
    with ThreadPoolExecutor(max_workers=1) as pool:
        writer = pool.submit(sql, f"BEGIN; SELECT pg_advisory_xact_lock({ngo_lock}); SELECT pg_sleep(2); COMMIT;")
        wait_for_lock(ngo_lock, writer)
        assert outcome(unattested)["outcome"] == "UNCONFIRMED"      # authorisation in flight
        assert outcome(unsealed_old)["outcome"] == "UNCONFIRMED"
        writer.result()
    racing = identifier(30)
    snapshot_row(racing, "0 seconds", minutes="0.05", sealed=False)
    snapshot_lock = f"hashtextextended('routing-snapshot-submission:{racing}',0)"
    with ThreadPoolExecutor(max_workers=1) as pool:
        writer = pool.submit(sql, f"BEGIN; {seal(racing)} SET LOCAL ROLE geolock_planner;"
                                  f"{candidate_sql(racing, identifier(63))} SELECT pg_sleep(5); COMMIT;")
        wait_for_lock(snapshot_lock, writer)
        wait_past(racing)
        assert outcome(racing)["outcome"] == "UNCONFIRMED"          # writer in flight: never terminal
        writer.result()
    sql(f"SET ROLE geolock_planner; {candidate_sql(racing, identifier(64))}", error="SNAPSHOT_EXPIRED")
    raced = outcome(racing)
    assert raced["outcome"] == "EXPIRED_UNATTESTED" and len(raced["candidate_ids"]) == 1
    with ThreadPoolExecutor(max_workers=1) as pool:
        holder = pool.submit(sql, f"BEGIN; SELECT pg_advisory_xact_lock({ngo_lock}); SELECT pg_sleep(2); COMMIT;")
        wait_for_lock(ngo_lock, holder)
        attempt = pool.submit(sql, f"SELECT fixture.authorize('{raced['candidate_ids'][0]}');",
                              error="VALIDATED_FEASIBLE_PLAN_REQUIRED")
        holder.result()
        attempt.result()
    print("PASS races: in-flight authorisation or candidate writer is UNCONFIRMED; committed writer is still fenced")

    # An NGO may plan again: the recovery check never blocks a new snapshot.
    fresh_after = identifier(31)
    snapshot_row(fresh_after, "0 seconds", minutes="240")
    new_candidate = sql(f"SET ROLE geolock_planner; {candidate_sql(fresh_after, identifier(65))}")
    attest(new_candidate)
    new_route = sql(f"SELECT fixture.authorize('{new_candidate}');")
    assert outcome(fresh_after)["outcome"] == "COMMITTED_ROUTE" and outcome(fresh_after)["route_ids"] == [new_route]
    print("PASS a new request after retirement plans, attests and authorises normally")

    rollback = (SUPABASE / "tests" / NAME.replace(".sql", ".rollback.sql")).read_text(encoding="utf-8")
    sql(rollback)
    assert sql(body_md5) == "dc0fe3efb3bc143a2d0ab6e125fa2d54"
    sql(rollback, error="PHASE3_ROLLBACK_BASE_MISMATCH")
    assert outcome(unsealed_fresh)["outcome"] == "UNCONFIRMED"
    assert outcome(unattested)["outcome"] == "CANDIDATE_EXISTS"
    sql("CREATE TABLE fixture.restored AS SELECT pg_get_functiondef('public.get_my_historical_planning_recovery(uuid,uuid)'::regprocedure) AS def;")
    restored = sql("SELECT def FROM fixture.restored;")
    assert "EXPIRED_UNATTESTED" not in restored and "s.sealed_at IS NULL" in restored
    assert sql("SELECT proacl::text || '|' || prosecdef || '|' || pg_get_userbyid(proowner) FROM pg_proc "
               "WHERE oid = 'public.get_my_historical_planning_recovery(uuid,uuid)'::regprocedure;") == acl_before
    print("PASS rollback restores the 20261201 outcome rules, owner and ACL")


def main():
    static_contract()
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    with TemporaryDirectory(prefix="geolock-historical-terminal-") as directory:
        data = Path(directory) / "db"
        program("initdb", "-D", data, "-A", "trust", "-U", "routing_fixture",
                "--no-locale", "--encoding=UTF8", check=True, capture_output=True)

        def sql(query, error=None):
            result = program("psql", "-X", "-h", "127.0.0.1", "-p", port, "-U", "routing_fixture",
                             "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-Atq",
                             input=query, capture_output=True)
            if error is not None:
                assert result.returncode != 0 and error in result.stderr, result.stderr
            else:
                assert result.returncode == 0, result.stderr
            return result.stdout.strip()

        try:
            program("pg_ctl", "-D", data, "-l", Path(directory) / "postgres.log", "-o",
                    f"-h 127.0.0.1 -p {port}", "-w", "-t", 8, "start", check=True,
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            exercise(sql)
        finally:
            if (data / "postmaster.pid").exists():
                program("pg_ctl", "-D", data, "-m", "fast", "-w", "-t", 8, "stop",
                        check=True, capture_output=True)


if __name__ == "__main__":
    main()
