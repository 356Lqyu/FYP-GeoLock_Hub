"""Run the migration in a fresh loopback PostgreSQL instance. Never reuses a DSN."""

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
NAME = "20261201100000_historical_planning_recovery.sql"
ENV = {key: value for key, value in os.environ.items() if not key.upper().startswith("PG")}
BINDIR = Path(subprocess.check_output(["pg_config", "--bindir"], text=True, env=ENV).strip())


def program(name, *args, **options):
    return subprocess.run(
        [str(BINDIR / name), *map(str, args)],
        encoding="utf-8",
        timeout=20,
        env=ENV,
        **options,
    )


def identifier(number):
    return str(UUID(int=number))


def exercise(sql):
    owner, other = identifier(1), identifier(2)
    matrix = identifier(3)
    old, fresh, busy, receipt_snapshot, rollout = map(identifier, [4, 5, 6, 7, 16])
    baseline = (SUPABASE / "GeoLock_Hub_Complete_Setup.sql").read_text(encoding="utf-8")
    submit = re.search(r"^CREATE FUNCTION public\.submit_routing_candidate\(.*?\$\$;", baseline, re.M | re.S)
    assert submit is not None
    sql(f"""
      CREATE ROLE anon;
      CREATE ROLE authenticated;
      CREATE ROLE service_role;
      CREATE ROLE geolock_planner;
      CREATE SCHEMA auth;
      CREATE SCHEMA extensions;
      CREATE SCHEMA routing_private;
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
    """)

    def planning_request(snapshot):
        return str(uuid5(UUID(snapshot), "fixture-planning-request"))

    def snapshot_row(snapshot, offset, minutes="240"):
        sql(f"""
          INSERT INTO routing_private.snapshots VALUES
            ('{snapshot}','{planning_request(snapshot)}','{owner}',clock_timestamp() - interval '{offset}',
             '{{"policy":{{"horizon_minutes":{minutes}}}}}'::jsonb,clock_timestamp(),'{matrix}');
        """)

    snapshot_row(old, "5 hours")
    snapshot_row(fresh, "5 minutes", "240.5")
    snapshot_row(receipt_snapshot, "5 hours")
    snapshot_row(rollout, "5 hours")

    def candidate_sql(snapshot, request, payload="{}"):
        return f"SELECT public.submit_routing_candidate('{request}','{snapshot}','{payload}') ->> 'candidate_id';"

    def wait_for_writer(key, worker):
        deadline = time.monotonic() + 3
        while sql(f"""SELECT EXISTS (SELECT FROM pg_locks WHERE locktype='advisory'
            AND granted AND objsubid=1 AND classid::bigint=(({key} >> 32) & 4294967295::bigint)
            AND objid::bigint=({key} & 4294967295::bigint));""") != "t":
            assert not worker.done() and time.monotonic() < deadline
            time.sleep(0.05)

    committed = identifier(8)
    old_committed = sql(f"SET ROLE geolock_planner; {candidate_sql(old, committed)}")
    migration = (SUPABASE / "migrations" / NAME).read_text(encoding="utf-8")
    rollout_request = identifier(17)
    rollout_lock = f"hashtextextended('routing-candidate:{rollout_request}',0)"
    with ThreadPoolExecutor(max_workers=1) as pool:
        writer = pool.submit(sql, f"BEGIN; SET ROLE geolock_planner;"
                                 f"{candidate_sql(rollout, rollout_request)} SELECT pg_sleep(2); COMMIT;")
        wait_for_writer(rollout_lock, writer)
        assert sql("SELECT count(*) FROM routing_private.candidates;") == "1"
        sql(migration)
        writer.result()

    def outcome(snapshot, ngo=owner, isolation="READ COMMITTED", request=None, error=None):
        result = sql(f"""
          BEGIN ISOLATION LEVEL {isolation} READ ONLY;
          SET LOCAL ROLE authenticated;
          SET LOCAL "request.jwt.claim.sub" TO '{ngo}';
          SELECT public.get_my_historical_planning_recovery('{request or planning_request(snapshot)}','{snapshot}');
          ROLLBACK;
        """, error=error)
        return json.loads(result) if error is None else None

    new_request = identifier(9)
    assert sql(f"SET ROLE geolock_planner; {candidate_sql(old, committed)}") == old_committed
    sql(f"SET ROLE geolock_planner; {candidate_sql(old,new_request)}", error="SNAPSHOT_EXPIRED")
    different_payload = '{"different":true}'
    sql(f"SET ROLE geolock_planner; {candidate_sql(old, committed, different_payload)}", error="REQUEST_CONFLICT")
    new_candidate = sql(f"SET ROLE geolock_planner; {candidate_sql(fresh,new_request)}")
    assert outcome(fresh)["candidate_ids"] == [new_candidate]
    assert outcome(fresh)["outcome"] == "CANDIDATE_EXISTS"
    assert outcome(rollout)["outcome"] == "CANDIDATE_EXISTS"
    assert outcome(receipt_snapshot)["outcome"] == "EXPIRED_NO_COMMIT"
    assert outcome(receipt_snapshot, isolation="REPEATABLE READ")["outcome"] == "UNCONFIRMED"
    outcome(receipt_snapshot, ngo=other, error="HISTORICAL_PLANNING_UNAVAILABLE")
    outcome(receipt_snapshot, request=identifier(99), error="HISTORICAL_PLANNING_UNAVAILABLE")
    sql(f"SET ROLE anon; SELECT public.get_my_historical_planning_recovery('{planning_request(old)}','{old}');",
        error="permission denied")
    print("PASS rollout drains old writes, unexpired and expired insertion, replay, ownership, isolation and ACL")

    auto = uuid5(UUID(receipt_snapshot), "geolock-worker-v1:authorize-auto-now")
    sql(f"INSERT INTO routing_private.requests VALUES ('{owner}','{auto}','AUTHORIZE','{{}}');")
    proof = outcome(receipt_snapshot)
    assert proof["outcome"] == "UNCONFIRMED" and proof["receipt_request_ids"] == [str(auto)]
    sql("DELETE FROM routing_private.requests;")
    sql(f"INSERT INTO routing_private.requests VALUES ('{owner}','{identifier(10)}','AUTHORIZE_START','{{}}');")
    assert outcome(receipt_snapshot)["outcome"] == "UNCONFIRMED"
    sql("DELETE FROM routing_private.requests;")
    sql(f"INSERT INTO routing_private.requests VALUES ('{owner}','{identifier(10)}','AUTHORIZE',"
        f" jsonb_build_object('candidate_id','{old_committed}'));")
    assert outcome(receipt_snapshot)["outcome"] == "EXPIRED_NO_COMMIT"
    sql(f"INSERT INTO routing_private.validations SELECT candidate_id,digest FROM routing_private.candidates"
        f" WHERE candidate_id='{old_committed}';"
        f"INSERT INTO routing_private.bindings VALUES ('{identifier(11)}','{owner}','{old_committed}');")
    proof = outcome(old)
    assert proof["outcome"] == "COMMITTED_ROUTE" and proof["route_ids"] == [identifier(11)]
    assert proof["attested_candidate_ids"] == [old_committed]
    sql(f"INSERT INTO public.pickup_routes VALUES ('{identifier(12)}','{owner}','{matrix}',NULL);")
    assert outcome(receipt_snapshot)["outcome"] == "COMMITTED_ROUTE"
    sql("DELETE FROM public.pickup_routes;")
    print("PASS candidate, attestation, binding, route and complete/incomplete receipt correlation")

    # A candidate written before expiry remains uncommitted across its horizon.
    snapshot_row(busy, "239 minutes 55 seconds")
    snapshot_lock = f"hashtextextended('routing-snapshot-submission:{busy}',0)"
    ngo_lock = f"hashtextextended('routing-ngo:{owner}',0)"
    writer_request = identifier(13)
    with ThreadPoolExecutor(max_workers=1) as pool:
        writer = pool.submit(sql, f"BEGIN; SET ROLE geolock_planner;"
                                 f"{candidate_sql(busy,writer_request)} SELECT pg_sleep(6); COMMIT;")
        wait_for_writer(snapshot_lock, writer)
        assert outcome(busy)["outcome"] == "UNCONFIRMED"
        sql(f"SET ROLE geolock_planner; {candidate_sql(busy,identifier(15))}", error="SNAPSHOT_EXPIRED")
        writer.result()
        assert outcome(busy)["outcome"] == "CANDIDATE_EXISTS"
        writer = pool.submit(sql, f"BEGIN; SELECT pg_advisory_xact_lock({ngo_lock}); SELECT pg_sleep(2); COMMIT;")
        wait_for_writer(ngo_lock, writer)
        assert outcome(receipt_snapshot)["outcome"] == "UNCONFIRMED"
        writer.result()
    assert outcome(receipt_snapshot)["outcome"] == "EXPIRED_NO_COMMIT"
    sql("ALTER TABLE routing_private.candidates DISABLE TRIGGER fence_expired_routing_candidate;")
    assert outcome(receipt_snapshot)["outcome"] == "UNCONFIRMED"
    sql("ALTER TABLE routing_private.candidates ENABLE ALWAYS TRIGGER fence_expired_routing_candidate;")
    print("PASS candidate and authorization writer races, retained commit, and disabled fence")

    rollback = (SUPABASE / "tests" / NAME.replace(".sql", ".rollback.sql")).read_text(encoding="utf-8")
    sql(rollback)
    assert sql("SELECT to_regprocedure('public.get_my_historical_planning_recovery(uuid,uuid)') IS NULL;") == "t"
    assert sql(f"SET ROLE geolock_planner; {candidate_sql(receipt_snapshot,identifier(14))}")
    print("PASS full rollback restores the old insertion behavior")


def main():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    with TemporaryDirectory(prefix="geolock-historical-recovery-") as directory:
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
