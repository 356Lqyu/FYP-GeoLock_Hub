"""Worker database availability: classification, startup gate and recovery.

Offline only: synthetic connections, synthetic HTTP errors and the in-memory
FakeDatabase from test_worker_flow. No network, no credentials, never DEV/KLSEL.
"""
from contextlib import redirect_stdout, redirect_stderr
from datetime import datetime, timedelta, timezone
from io import BytesIO, StringIO
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import MagicMock, patch
import json
import sys
import unittest
import urllib.error

import psycopg

from backend.routing.database.supabase_rpc import RoleRpc, JsonHttp, PRE_EXECUTION_PHASES
from backend.routing.service import http_api
from backend.routing.service.errors import WorkerError
from backend.routing.service.http_api import Application, verify_database_roles, request_event
from backend.routing.service.journal import Journal
from backend.routing.service.planner_service import RoutingWorker
from backend.routing.service.validator_service import Validator
from backend.routing.tests.service.test_worker_flow import (
    FakeDatabase, FakeGraph, FakeSession, SID, REQ, CID)

SECRET = 'synthetic-password-Xy9'
UUID1 = '00000000-0000-0000-0000-000000000001'


class AuthState(psycopg.OperationalError):
    """A server-reported authentication failure (SQLSTATE class 28)."""
    sqlstate = '28P01'


class PermissionState(psycopg.ProgrammingError):
    sqlstate = '42501'


class BusyState(psycopg.OperationalError):
    sqlstate = '40001'


def wrong_password():
    raise psycopg.OperationalError(
        'connection failed: FATAL: password authentication failed for user geolock_x_login '
        + SECRET)


def connection(fail_sql=None, error=None, *, commit_error=None, login_ok=True, value=None):
    """Synthetic psycopg connection; optionally fails at one SQL prefix or at commit."""
    conn = MagicMock()
    conn.__enter__.return_value = conn
    if commit_error is not None:
        conn.__exit__.side_effect = commit_error
    else:
        conn.__exit__.return_value = False
    cur = conn.cursor.return_value.__enter__.return_value
    executed = []

    def execute(sql, params=None):
        executed.append(sql)
        if fail_sql and sql.startswith(fail_sql):
            raise error
    cur.execute.side_effect = execute
    cur.fetchone.side_effect = [(login_ok,), (value if value is not None else datetime.now(timezone.utc),)]
    conn.executed = executed
    return conn


def rpc(role, conn_or_fail):
    if callable(conn_or_fail) and not isinstance(conn_or_fail, MagicMock):
        return RoleRpc('', role, connect=conn_or_fail)
    return RoleRpc('', role, connect=lambda: conn_or_fail)


CALLS = {
    'geolock_planner': ('read_pending_routing_snapshot', (UUID1,), 'PLANNER_DATABASE_UNAVAILABLE'),
    'geolock_graph_worker': ('store_routing_matrix', (UUID1, UUID1, {}), 'PLANNER_DATABASE_UNAVAILABLE'),
    'geolock_validator': ('read_routing_work_item', (UUID1,), 'VALIDATOR_DATABASE_UNAVAILABLE'),
}


class ClassificationTests(unittest.TestCase):
    def assert_safe(self, error, code, status=503, retryable=True):
        self.assertEqual(error.code, code)
        self.assertEqual(error.status, status)
        self.assertEqual(error.retryable, retryable)
        self.assertEqual(str(error), code)
        self.assertIsNone(error.__cause__)
        self.assertTrue(error.__suppress_context__)
        self.assertNotIn(SECRET, repr(error.args))

    def test_wrong_password_before_connection_for_each_role(self):
        for role, (name, args, code) in CALLS.items():
            with self.subTest(role=role):
                with self.assertRaises(WorkerError) as result:
                    rpc(role, wrong_password).call(name, *args)
                self.assert_safe(result.exception, code)

    def test_server_authentication_sqlstate_is_unavailable_not_rejected(self):
        def fail():
            raise AuthState('synthetic ' + SECRET)
        with self.assertRaises(WorkerError) as result:
            rpc('geolock_planner', fail).call('read_pending_routing_snapshot', UUID1)
        self.assert_safe(result.exception, 'PLANNER_DATABASE_UNAVAILABLE')

    def test_failures_during_session_setup_are_known_unsent(self):
        for prefix in ('SET LOCAL ROLE', "SET LOCAL statement_timeout", 'SELECT pg_has_role'):
            with self.subTest(prefix=prefix):
                conn = connection(prefix, psycopg.OperationalError('synthetic connection is closed'))
                with self.assertRaises(WorkerError) as result:
                    rpc('geolock_validator', conn).call('read_routing_work_item', UUID1)
                self.assert_safe(result.exception, 'VALIDATOR_DATABASE_UNAVAILABLE')
                self.assertFalse(any(sql.startswith('SELECT public.') for sql in conn.executed))

    def test_failure_while_rpc_executes_remains_uncertain(self):
        conn = connection('SELECT public.submit_routing_candidate',
                          psycopg.OperationalError('synthetic server closed the connection'))
        with self.assertRaises(WorkerError) as result:
            rpc('geolock_planner', conn).call('submit_routing_candidate', UUID1, UUID1, {})
        self.assert_safe(result.exception, 'RPC_OUTCOME_UNKNOWN_RETRY_SAME_REQUEST')

    def test_failure_at_commit_remains_uncertain(self):
        conn = connection(commit_error=psycopg.OperationalError('synthetic connection reset'),
                          value={'ok': True})
        with self.assertRaises(WorkerError) as result:
            rpc('geolock_graph_worker', conn).call('store_routing_matrix', UUID1, UUID1, {})
        self.assert_safe(result.exception, 'RPC_OUTCOME_UNKNOWN_RETRY_SAME_REQUEST')

    def test_failure_while_fetching_rpc_result_remains_uncertain(self):
        conn = connection()
        conn.cursor.return_value.__enter__.return_value.fetchone.side_effect = [
            (True,), psycopg.OperationalError('synthetic connection is closed')]
        with self.assertRaises(WorkerError) as result:
            rpc('geolock_validator', conn).call('attest_routing_candidate', UUID1, 'd', {})
        self.assert_safe(result.exception, 'RPC_OUTCOME_UNKNOWN_RETRY_SAME_REQUEST')

    def test_database_answers_during_execution_are_unchanged(self):
        for error, code in ((PermissionState('synthetic'), 'WORKER_DATABASE_PERMISSION_DENIED'),
                            (BusyState('synthetic'), 'DATABASE_BUSY_RETRY')):
            with self.subTest(code=code):
                conn = connection('SELECT public.', error)
                with self.assertRaises(WorkerError) as result:
                    rpc('geolock_planner', conn).call('seal_routing_snapshot', UUID1, UUID1)
                self.assertEqual(result.exception.code, code)

    def test_clock_read_never_reports_an_uncertain_rpc(self):
        conn = connection()
        conn.cursor.return_value.__enter__.return_value.fetchone.side_effect = [
            (True,), psycopg.OperationalError('synthetic connection is closed')]
        with self.assertRaises(WorkerError) as result:
            rpc('geolock_planner', conn).now()
        self.assert_safe(result.exception, 'PLANNER_DATABASE_UNAVAILABLE')

    def test_unsafe_login_role_separation_is_preserved(self):
        conn = connection(login_ok=False)
        with self.assertRaises(WorkerError) as result:
            rpc('geolock_planner', conn).call('read_pending_routing_snapshot', UUID1)
        self.assertEqual(result.exception.code, 'UNSAFE_WORKER_LOGIN')
        self.assertFalse(any(sql.startswith('SELECT public.') for sql in conn.executed))

    def test_sent_phases_are_never_treated_as_unsent(self):
        self.assertTrue({'execute_rpc', 'fetch_result', 'transaction_end'}.isdisjoint(PRE_EXECUTION_PHASES))


class ValidatorTransportTests(unittest.TestCase):
    def relay(self, status, code):
        body = json.dumps({'error': {'code': code, 'retryable': False}}).encode()
        error = urllib.error.HTTPError('http://127.0.0.1:8788/v1/validate', status, 'synthetic', {}, BytesIO(body))
        opener = MagicMock()
        opener.open.side_effect = error
        with patch('backend.routing.database.supabase_rpc.urllib.request.build_opener', return_value=opener):
            with self.assertRaises(WorkerError) as result:
                JsonHttp().request('http://127.0.0.1:8788/v1/validate', token='t' * 32, body={})
        return result.exception

    def test_validator_database_unavailable_is_relayed_as_retryable(self):
        error = self.relay(503, 'VALIDATOR_DATABASE_UNAVAILABLE')
        self.assertEqual((error.code, error.status, error.retryable), ('VALIDATOR_DATABASE_UNAVAILABLE', 503, True))

    def test_validator_database_configuration_failures_are_not_route_verdicts(self):
        for code in ('WORKER_DATABASE_PERMISSION_DENIED', 'UNSAFE_WORKER_LOGIN'):
            with self.subTest(code=code):
                error = self.relay(503, code)
                self.assertEqual((error.code, error.status, error.retryable),
                                 ('VALIDATOR_DATABASE_UNAVAILABLE', 503, False))

    def test_existing_validator_mappings_are_unchanged(self):
        self.assertEqual(self.relay(503, 'RPC_OUTCOME_UNKNOWN_RETRY_SAME_REQUEST').code,
                         'RPC_OUTCOME_UNKNOWN_RETRY_SAME_REQUEST')
        self.assertEqual(self.relay(422, 'INDEPENDENT_VALIDATION_FAILED').code, 'VALIDATOR_REJECTED_CANDIDATE')


def planner_app(planner, graph):
    return Application(worker=SimpleNamespace(planner=planner, graph=SimpleNamespace(rpc=graph)), active=True)


class StartupGateTests(unittest.TestCase):
    def run_gate(self, app):
        emitted = []
        try:
            verified = verify_database_roles(app, emit=emitted.append)
            return verified, emitted, None
        except WorkerError as error:
            return None, emitted, error

    def test_healthy_planner_and_graph_logins_verify(self):
        app = planner_app(rpc('geolock_planner', connection()), rpc('geolock_graph_worker', connection()))
        verified, emitted, error = self.run_gate(app)
        self.assertTrue(verified)
        self.assertIsNone(error)
        self.assertEqual(emitted, [])
        self.assertEqual(app.health(), {'status': 'ACTIVE', 'project_ref': app.project_ref,
                                        'database_verified_at_start': True})

    def test_wrong_planner_password_blocks_startup_without_secrets(self):
        graph_conn = MagicMock(side_effect=AssertionError('graph must not be tried after planner failed'))
        app = planner_app(rpc('geolock_planner', wrong_password), RoleRpc('', 'geolock_graph_worker', connect=graph_conn))
        verified, emitted, error = self.run_gate(app)
        self.assertEqual(error.code, 'DATABASE_VERIFICATION_FAILED')
        report = json.loads(emitted[0])
        self.assertEqual((report['status'], report['role'], report['error_code'], report['serving']),
                         ('DATABASE_VERIFICATION_FAILED', 'geolock_planner', 'PLANNER_DATABASE_UNAVAILABLE', False))
        self.assertEqual(report['failure']['failed_operation'], 'connect')
        self.assertIn('AUTH_REJECTION_MARKER', report['failure']['markers'])
        self.assertNotIn(SECRET, emitted[0])
        self.assertNotIn('geolock_x_login', emitted[0])
        self.assertFalse(app.database_verified)
        self.assertFalse(app.health()['database_verified_at_start'])
        graph_conn.assert_not_called()

    def test_wrong_graph_worker_password_blocks_startup(self):
        app = planner_app(rpc('geolock_planner', connection()), rpc('geolock_graph_worker', wrong_password))
        _, emitted, error = self.run_gate(app)
        self.assertEqual(error.code, 'DATABASE_VERIFICATION_FAILED')
        self.assertEqual(json.loads(emitted[0])['role'], 'geolock_graph_worker')
        self.assertFalse(app.database_verified)

    def test_wrong_validator_password_blocks_validator_startup(self):
        app = Application(validator=Validator(rpc('geolock_validator', wrong_password)),
                          validator_token='v' * 32, active=True)
        _, emitted, error = self.run_gate(app)
        self.assertEqual(error.code, 'DATABASE_VERIFICATION_FAILED')
        report = json.loads(emitted[0])
        self.assertEqual((report['role'], report['error_code']), ('geolock_validator', 'VALIDATOR_DATABASE_UNAVAILABLE'))
        self.assertNotIn(SECRET, emitted[0])

    def test_healthy_validator_verifies(self):
        app = Application(validator=Validator(rpc('geolock_validator', connection())),
                          validator_token='v' * 32, active=True)
        verified, _, error = self.run_gate(app)
        self.assertTrue(verified)
        self.assertIsNone(error)

    def test_disabled_worker_makes_no_database_call(self):
        app = Application(active=False)
        verified, emitted, error = self.run_gate(app)
        self.assertFalse(verified)
        self.assertEqual((emitted, error), ([], None))
        self.assertEqual(app.health()['status'], 'DISABLED')

    def test_runtime_failure_observer_is_restored_after_the_gate(self):
        planner = rpc('geolock_planner', connection())
        sentinel = MagicMock()
        planner.failure_observer = sentinel
        verify_database_roles(planner_app(planner, rpc('geolock_graph_worker', connection())), emit=lambda _: None)
        self.assertIs(planner.failure_observer, sentinel)

    def main_with(self, app):
        server = MagicMock()
        out, err = StringIO(), StringIO()
        with patch.object(http_api, 'application_from_env', return_value=app), \
             patch.object(http_api, 'ThreadingHTTPServer', return_value=server) as factory, \
             patch.object(sys, 'argv', ['http_api', '--mode', 'planner']), \
             patch.dict('os.environ', {}, clear=False), redirect_stdout(out), redirect_stderr(err):
            for name in ('GEOLOCK_TLS_CERT', 'GEOLOCK_TLS_KEY', 'GEOLOCK_CORS_ORIGINS'):
                __import__('os').environ.pop(name, None)
            try:
                http_api.main()
                code = 0
            except SystemExit as exit_:
                code = exit_.code
        return code, factory, server, out.getvalue(), err.getvalue()

    def test_main_never_serves_or_prints_active_when_verification_fails(self):
        app = planner_app(rpc('geolock_planner', wrong_password), rpc('geolock_graph_worker', connection()))
        code, factory, server, out, err = self.main_with(app)
        self.assertEqual(code, 2)
        factory.assert_not_called()
        server.serve_forever.assert_not_called()
        self.assertNotIn('"status":"ACTIVE"', out)
        self.assertIn('DATABASE_VERIFICATION_FAILED', out + err)
        self.assertNotIn(SECRET, out + err)

    def test_main_serves_and_reports_active_after_verification(self):
        app = planner_app(rpc('geolock_planner', connection()), rpc('geolock_graph_worker', connection()))
        code, factory, server, out, _ = self.main_with(app)
        self.assertEqual(code, 0)
        factory.assert_called_once()
        server.serve_forever.assert_called_once()
        self.assertIn('"status":"ACTIVE"', out)
        self.assertTrue(app.database_verified)

    def test_operator_log_keeps_only_fixed_labels(self):
        out = StringIO()
        with redirect_stdout(out):
            request_event(dict(stage='rpc_failed', role='geolock_planner', rpc_phase='connect',
                               failure_domain='UNSTRUCTURED_CONNECTION_FAILURE',
                               markers=['AUTH_REJECTION_MARKER'], message=SECRET, dsn='host=x password=' + SECRET))
        line = json.loads(out.getvalue())
        self.assertEqual(line['failure_domain'], 'UNSTRUCTURED_CONNECTION_FAILURE')
        self.assertEqual(line['markers'], ['AUTH_REJECTION_MARKER'])
        self.assertNotIn(SECRET, out.getvalue())
        out = StringIO()
        with redirect_stdout(out):
            request_event(dict(stage='rpc_failed', failure_domain='raw text ' + SECRET, markers=[SECRET]))
        self.assertNotIn(SECRET, out.getvalue())


class WorkerRecoveryTests(unittest.TestCase):
    """Wrong credentials, then the same saved IDs after the operator fixes them."""
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = temp.name
        self.db = FakeDatabase()
        self.graph = FakeGraph(self.db)
        self.session = FakeSession(self.db)

    def worker(self, planner=None, graph=None, validator=None, **kwargs):
        return RoutingWorker(planner or self.db, graph or self.graph, validator or Validator(self.db),
                             Journal(self.root), **kwargs)

    def test_wrong_planner_password_then_retry_same_ids(self):
        broken = self.worker(planner=RoleRpc('', 'geolock_planner', connect=wrong_password))
        with self.assertRaises(WorkerError) as result:
            broken.plan(self.session, SID, REQ)
        self.assertEqual(result.exception.code, 'PLANNER_DATABASE_UNAVAILABLE')
        self.assertEqual(self.db.calls, [])
        self.assertIsNone(Journal(self.root).get(SID, 'computed'))
        fixed = self.worker().plan(self.session, SID, REQ)
        self.assertEqual((fixed['candidate_id'], fixed['validation_status']), (CID, 'ATTESTED'))
        self.assertEqual(self.db.calls.count('submit_routing_candidate'), 1)
        self.assertEqual(self.db.calls.count('seal_routing_snapshot'), 1)
        self.assertFalse(fixed['dispatch_authority_issued'])
        self.assertFalse(self.db.authorized)

    def test_wrong_graph_worker_password_then_retry_same_ids(self):
        graph = FakeGraph(self.db)
        graph.rpc = RoleRpc('', 'geolock_graph_worker', connect=wrong_password)
        with self.assertRaises(WorkerError) as result:
            self.worker(graph=graph).plan(self.session, SID, REQ)
        self.assertEqual(result.exception.code, 'PLANNER_DATABASE_UNAVAILABLE')
        self.assertIsNone(self.db.bundle['snapshot']['sealed_at'])
        self.assertIsNone(self.db.candidate)
        fixed = self.worker().plan(self.session, SID, REQ)
        self.assertEqual(fixed['candidate_id'], CID)
        self.assertEqual(self.db.calls.count('submit_routing_candidate'), 1)

    def test_wrong_validator_password_then_retry_same_ids_without_duplicates(self):
        broken = self.worker(validator=Validator(RoleRpc('', 'geolock_validator', connect=wrong_password)))
        with self.assertRaises(WorkerError) as result:
            broken.plan(self.session, SID, REQ)
        self.assertEqual(result.exception.code, 'VALIDATOR_DATABASE_UNAVAILABLE')
        candidate = dict(self.db.candidate)
        self.assertIsNone(self.db.attestation)
        self.assertFalse(self.db.authorized)
        self.assertIsNone(Journal(self.root).get(SID, 'result'))
        fixed = self.worker(solve=lambda _: self.fail('No second solve after the persisted payload')).plan(
            self.session, SID, REQ)
        self.assertEqual(fixed['candidate_id'], CID)
        self.assertEqual(self.db.candidate, candidate)          # same single candidate
        self.assertIsNotNone(self.db.attestation)
        self.assertEqual(self.graph.builds, 1)                   # no second matrix
        self.assertEqual(self.db.calls.count('seal_routing_snapshot'), 1)
        self.assertFalse(self.db.authorized)                     # still no route or dispatch

    def test_planner_failure_then_stale_retry_creates_nothing(self):
        with self.assertRaises(WorkerError):
            self.worker(planner=RoleRpc('', 'geolock_planner', connect=wrong_password)).plan(self.session, SID, REQ)
        self.db.clock += timedelta(seconds=301)
        with self.assertRaises(WorkerError) as result:
            self.worker().plan(self.session, SID, REQ)
        self.assertEqual((result.exception.code, result.exception.status), ('SNAPSHOT_STALE', 409))
        self.assertIsNone(self.db.candidate)
        self.assertIsNone(self.db.bundle['snapshot']['sealed_at'])
        self.assertNotIn('submit_routing_candidate', self.db.calls)

    def test_validator_failure_then_stale_retry_never_attests(self):
        with self.assertRaises(WorkerError):
            self.worker(validator=Validator(RoleRpc('', 'geolock_validator', connect=wrong_password))).plan(
                self.session, SID, REQ)
        self.db.clock += timedelta(seconds=301)
        with self.assertRaises(WorkerError) as result:
            self.worker().plan(self.session, SID, REQ)
        self.assertEqual(result.exception.code, 'SNAPSHOT_STALE')
        self.assertIsNone(self.db.attestation)
        self.assertFalse(self.db.authorized)


if __name__ == '__main__':
    unittest.main()
