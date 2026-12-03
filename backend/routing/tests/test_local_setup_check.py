"""Offline: the isolated disabled-worker /health contract used by Test-LocalRoutingSetup.

No credentials, no activation, no database. The live part starts the real HTTP
service unactivated on a free loopback port, exactly like local_setup_check.py.
"""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time
import unittest
import urllib.request

from backend.routing.windows.local_setup_check import disabled_health_ok

ROOT = Path(__file__).resolve().parents[3]
KLSEL = 'ppwmdsyoesvhgmqiaoxa'
GOOD = {'project_ref': KLSEL, 'status': 'DISABLED', 'database_verified_at_start': False}


class DisabledHealthContract(unittest.TestCase):
    def test_exact_disabled_contract_passes(self):
        self.assertTrue(disabled_health_ok(200, dict(GOOD), KLSEL))

    def test_every_deviation_fails(self):
        cases = {
            'http status': (503, GOOD),
            'active': (200, {**GOOD, 'status': 'ACTIVE'}),
            'verified at start': (200, {**GOOD, 'database_verified_at_start': True}),
            'verification flag as 0': (200, {**GOOD, 'database_verified_at_start': 0}),
            'verification flag null': (200, {**GOOD, 'database_verified_at_start': None}),
            'verification flag missing (pre-Phase 1 worker)': (200, {'project_ref': KLSEL, 'status': 'DISABLED'}),
            'wrong project (OLD DEV)': (200, {**GOOD, 'project_ref': 'rcgyuwiidqvrgbxswhqj'}),
            'extra key': (200, {**GOOD, 'mode': 'planner'}),
            'not an object': (200, ['DISABLED']),
        }
        for label, (status, value) in cases.items():
            with self.subTest(label):
                self.assertFalse(disabled_health_ok(status, value, KLSEL))


class IsolatedDisabledServer(unittest.TestCase):
    def test_real_unactivated_worker_matches_the_contract(self):
        env = {k: v for k, v in os.environ.items() if not k.upper().startswith(('GEOLOCK_', 'PG', 'PSYCOPG_'))}
        env.update(GEOLOCK_ENVIRONMENT='KLSEL', PYTHONDONTWRITEBYTECODE='1')
        for mode in ('validator', 'planner'):
            with self.subTest(mode=mode):
                with socket.socket() as reserve:
                    reserve.bind(('127.0.0.1', 0))
                    port = reserve.getsockname()[1]
                process = subprocess.Popen([sys.executable, '-B', '-m', 'backend.routing.service', '--mode', mode,
                                            '--host', '127.0.0.1', '--port', str(port)], cwd=ROOT, env=env,
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                try:
                    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
                    deadline, observed = time.monotonic() + 15, None
                    while observed is None and process.poll() is None and time.monotonic() < deadline:
                        try:
                            with opener.open(f'http://127.0.0.1:{port}/health', timeout=1) as response:
                                observed = (response.status, json.load(response))
                        except OSError:
                            time.sleep(.1)
                    self.assertIsNotNone(observed, 'disabled worker did not answer /health')
                    self.assertTrue(disabled_health_ok(*observed, KLSEL), observed)
                finally:
                    process.terminate()
                    process.wait(timeout=5)


if __name__ == '__main__':
    unittest.main()
