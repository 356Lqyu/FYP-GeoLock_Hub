"""Exercise the notification migration on disposable loopback PostgreSQL."""

import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import tempfile

from donation_information_readers_isolated_test import postgres_binary

SUPABASE = Path(__file__).resolve().parents[1]
SCHEMA = SUPABASE / "GeoLock_Hub_Complete_Setup.sql"
MIGRATION = SUPABASE / "migrations/20261201110000_shared_notification_feed.sql"
TEST = Path(__file__).with_suffix(".sql")
CONSOLIDATION = SUPABASE / "migrations/20261201120000_consolidate_reconciliation_notifications.sql"
CONSOLIDATION_TEST = TEST.with_name("reconciliation_notification_feed_test.sql")
TABLES = (
    "user_profiles", "donor_profiles", "ngo_profiles", "donations", "listings",
    "donation_claims", "claim_leases", "claim_reconciliation_cases",
    "claim_reconciliation_evidence", "community_hubs", "hub_batches",
    "hub_batch_members", "hub_reservations", "hub_receipts", "donation_categories",
    "pickup_tasks", "pickup_routes", "audit_events",
)
FUNCTIONS = (
    "geolock_assert_my_hub", "geolock_hub_dropoff_status",
    "geolock_hub_reference", "get_my_hub_activity",
)


def fixture_schema():
    source = SCHEMA.read_text(encoding="utf-8")
    names = [f"TABLE public.{name} " for name in TABLES]
    names += [f"TABLE routing_private.{name} " for name in ("bindings", "items", "candidates")]
    names += [f"FUNCTION public.{name}(" for name in FUNCTIONS]
    objects = []
    for name in names:
        match = re.search(rf"^CREATE {re.escape(name)}.*?(?=\n\n--\n)", source, re.M | re.S)
        if match is None:
            raise ValueError(f"Missing fixture definition for {name}")
        objects.append(match.group())
    return "\n".join((
        "CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;",
        "CREATE SCHEMA auth; CREATE SCHEMA routing_private;",
        "CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$"
        " SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;",
        *objects,
    ))


def main():
    initdb, pg_ctl, psql = map(postgres_binary, ("initdb", "pg_ctl", "psql"))
    env = {key: value for key, value in os.environ.items() if not key.upper().startswith("PG")}
    env["PGCLIENTENCODING"] = "UTF8"
    with tempfile.TemporaryDirectory(prefix="geolock-notifications-") as directory:
        scratch = Path(directory)
        data = scratch / "data"
        password = scratch / "password"
        env["PGPASSWORD"] = secrets.token_hex(24)
        password.write_text(env["PGPASSWORD"])
        schema = scratch / "schema.sql"
        schema.write_text(fixture_schema(), encoding="utf-8")
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]

        def run(*args):
            subprocess.run(args, cwd=scratch, env=env, check=True, timeout=75)

        run(initdb, "-D", str(data), "-U", "postgres", "-A", "scram-sha-256",
            "--encoding=UTF8", "--no-locale", "--pwfile", str(password))
        password.unlink()
        try:
            run(pg_ctl, "-D", str(data), "-l", str(scratch / "postgres.log"),
                "-w", "-t", "25", "-o", f"-h 127.0.0.1 -p {port}", "start")
            run(psql, "-X", "-w", "-h", "127.0.0.1", "-p", str(port),
                "-U", "postgres", "-d", "postgres", "-v", "ON_ERROR_STOP=1",
                "-f", str(schema), "-f", str(MIGRATION), "-f", str(TEST),
                "-f", str(CONSOLIDATION), "-f", str(CONSOLIDATION_TEST))
        finally:
            status = subprocess.run([pg_ctl, "-D", str(data), "status"],
                                    cwd=scratch, env=env, timeout=15)
            if status.returncode == 0:
                run(pg_ctl, "-D", str(data), "-m", "fast", "-w", "stop")


if __name__ == "__main__":
    main()
