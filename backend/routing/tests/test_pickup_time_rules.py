"""Pickup-time rule (policy v3) for snapshot.py; synthetic data only, no database.

The cases in pickup_time_rule_cases.json (kept outside fixtures/, which holds scenario JSON only) are the SAME cases the SQL test
supabase/tests/pickup_time_rules/run_pickup_time_rules_local_test.sh evaluates with
routing_private.permitted_pickup_interval, so both sides are held to one expectation.
"""
from dataclasses import asdict
from datetime import datetime, timedelta
from pathlib import Path
import copy
import json
import unittest

from backend.routing.contract import ContractError, PER_TASK_LEASE_ADMISSION
from backend.routing.snapshot import (PICKUP_TIME_RULE, PICKUP_TIME_RULE_2100, permitted_pickup_interval, prepare_bundle,
                                      solve_bundle, validate_work_item)
from backend.routing.tests.test_snapshot import synthetic_bundle

CASES = json.loads((Path(__file__).parent / 'pickup_time_rule_cases.json').read_text(encoding='utf-8'))
ts = datetime.fromisoformat


def scenario(bundle):
    return json.loads(prepare_bundle(bundle).snapshot.canonical_json)


def with_rule(bundle, sat_hours):
    """Cutoff 2026-10-24T00:05Z is Saturday 08:05 Asia/Kuala_Lumpur; horizon ends 12:05."""
    b = copy.deepcopy(bundle)
    b['snapshot']['body']['policy']['pickup_time_rule'] = PICKUP_TIME_RULE
    for o in b['snapshot']['body']['observations']:
        if o['hub'] is not None:
            o['hub']['operating_hours'] = sat_hours
    return b


class SharedCaseTests(unittest.TestCase):
    def test_python_matches_every_shared_case(self):
        self.assertGreaterEqual(len(CASES), 20)
        for c in CASES:
            with self.subTest(c['name']):
                o = c['observation']
                got = permitted_pickup_interval(o['listing']['source_type'] == 'DIRECT_DONATION', o.get('hub'),
                                                ts(c['start']), ts(c['end']), c['service_minutes'])
                if c['expected'] is None:
                    self.assertIsNone(got)
                else:
                    self.assertEqual(got, (ts(c['expected'][0]), ts(c['expected'][1])))
                    self.assertGreaterEqual((got[1] - got[0]).total_seconds(), c['service_minutes'] * 60)

    def test_v4_household_completion_boundary_and_myt_date(self):
        end = ts('2026-12-01T14:00:00+00:00')
        for start, fits in [('12:50:00', True), ('12:50:00.000001', False), ('13:00:00', False)]:
            with self.subTest(start=start):
                cut = ts(f'2026-12-01T{start}+00:00')
                got = permitted_pickup_interval(True, None, cut, end, 10, pickup_rule=PICKUP_TIME_RULE_2100)
                self.assertEqual(got, (cut, ts('2026-12-01T13:00:00+00:00')) if fits else None)
        cut = ts('2026-12-01T22:00:00+00:00')  # 06:00 the next day in MYT
        self.assertEqual(permitted_pickup_interval(True, None, cut, cut + timedelta(hours=4), 10,
                                                   pickup_rule=PICKUP_TIME_RULE_2100),
                         (ts('2026-12-02T01:00:00+00:00'), ts('2026-12-02T02:00:00+00:00')))


class SnapshotRuleTests(unittest.TestCase):
    def setUp(self):
        self.bundle = synthetic_bundle()

    def test_policy_without_rule_keeps_original_windows(self):
        plain = scenario(self.bundle)
        b = copy.deepcopy(self.bundle)
        for o in b['snapshot']['body']['observations']:
            if o['hub'] is not None:
                o['hub']['operating_hours'] = {'sun': [{'open': '09:00', 'close': '10:00'}]}
        # Hours captured in the observation are ignored by v1/v2 policies (only hub
        # location state tokens differ, because the captured hub row differs).
        with_hours = scenario(b)
        for x, y in zip(plain['input']['tasks'], with_hours['input']['tasks']):
            self.assertEqual(x['time_window'], y['time_window'])
        self.assertEqual(plain['input']['tasks'][0]['time_window']['start'], '2026-10-24T00:05:00+00:00')
        self.assertTrue(plain['input']['tasks'][0]['time_window']['provenance'].endswith('captured donor/listing windows'))

    def test_rule_narrows_household_and_hub_windows(self):
        s = scenario(with_rule(self.bundle, {'sat': [{'open': '10:00', 'close': '11:00'}]}))
        w = {t['task_id']: t['time_window'] for t in s['input']['tasks']}
        self.assertEqual((ts(w['TOY-DIRECT']['start']), ts(w['TOY-DIRECT']['end'])),
                         (ts('2026-10-24T09:00:00+08:00'), ts('2026-10-24T12:05:00+08:00')))
        self.assertEqual((ts(w['TOY-HUB-TASK']['start']), ts(w['TOY-HUB-TASK']['end'])),
                         (ts('2026-10-24T10:00:00+08:00'), ts('2026-10-24T11:00:00+08:00')))
        self.assertIn('captured hub operating hours', w['TOY-HUB-TASK']['provenance'])

    def test_closed_hub_is_excluded_not_planned(self):
        prepared = prepare_bundle(with_rule(self.bundle, {'mon': [{'open': '09:00', 'close': '17:00'}]}))
        s = json.loads(prepared.snapshot.canonical_json)
        self.assertEqual(s['admitted_task_ids'], ['TOY-DIRECT'])
        self.assertIn(('TOY-HUB-TASK', 'NO_SERVICE_WINDOW_IN_HORIZON'), prepared.excluded_observations)

    def test_unknown_rule_is_refused(self):
        b = copy.deepcopy(self.bundle)
        b['snapshot']['body']['policy']['pickup_time_rule'] = 'SOMETHING_ELSE'
        with self.assertRaises(ContractError):
            prepare_bundle(b)

    def test_planned_stops_finish_inside_hours_and_validator_accepts(self):
        b = with_rule(self.bundle, {'sat': [{'open': '10:00', 'close': '11:00'}]})
        comparison = solve_bundle(b)
        self.assertTrue(all(x[2].valid for x in comparison.results))
        plan = comparison.proposed_candidate
        stops = [st for r in plan.routes for st in r.stops]
        self.assertEqual(len(stops), 2)
        for st in stops:
            lo, hi = ((ts('2026-10-24T09:00:00+08:00'), ts('2026-10-24T18:00:00+08:00')) if st.task_id == 'TOY-DIRECT'
                      else (ts('2026-10-24T10:00:00+08:00'), ts('2026-10-24T11:00:00+08:00')))
            cut = ts('2026-10-24T00:05:00+00:00')
            self.assertGreaterEqual(cut + timedelta(microseconds=st.service_start_us), lo)
            self.assertLessEqual(cut + timedelta(microseconds=st.departure_us), hi)
        work = dict(**copy.deepcopy(b), candidate=dict(snapshot_id='SYNTHETIC-SNAPSHOT', digest='c' * 64,
                                                      body=dict(plan=asdict(plan))))
        self.assertFalse(validate_work_item(work, validator_build='unit')['dispatch_authority_issued'])

    def test_validator_rejects_a_stop_outside_hub_hours(self):
        b = with_rule(self.bundle, {'sat': [{'open': '10:00', 'close': '11:00'}]})
        plan = asdict(solve_bundle(b).proposed_candidate)
        work = dict(**copy.deepcopy(b), candidate=dict(snapshot_id='SYNTHETIC-SNAPSHOT', digest='c' * 64, body=dict(plan=plan)))
        # Same candidate replayed against a snapshot whose hub closes at 10:05: the
        # rebuilt window no longer contains the candidate's schedule.
        for o in work['snapshot']['body']['observations']:
            if o['hub'] is not None:
                o['hub']['operating_hours'] = {'sat': [{'open': '10:00', 'close': '10:05'}]}
        with self.assertRaises(ContractError):
            validate_work_item(work, validator_build='unit')

    def test_v4_late_household_candidate_validates_but_v3_excludes_it(self):
        b = with_rule(self.bundle, {'sat': [{'open': '17:00', 'close': '18:00'}]})
        snapshot = b['snapshot']
        snapshot['cutoff'] = '2026-10-24T12:46:00+00:00'  # 4 minutes to pickup + 10 minutes service
        snapshot['sealed_at'] = snapshot['cutoff']
        policy = snapshot['body']['policy']
        policy.update(direct_service_minutes=10, hub_service_minutes=15, dispatch_margin_minutes=15,
                      lease_admission=PER_TASK_LEASE_ADMISSION)
        for obs in snapshot['body']['observations']:
            obs['lease']['issued_at'] = '2026-10-24T09:00:00+00:00'
            obs['lease']['expires_at'] = '2026-10-24T15:00:00+00:00'
            for donation in obs['donations']:
                donation['availability_end'] = None
        self.assertEqual(scenario(b)['admitted_task_ids'], [])

        policy['pickup_time_rule'] = PICKUP_TIME_RULE_2100
        self.assertEqual(scenario(b)['admitted_task_ids'], ['TOY-DIRECT'])
        plan = solve_bundle(b).proposed_candidate
        stop, = plan.routes[0].stops
        self.assertEqual(stop.departure_us, 14 * 60_000_000)
        work = dict(**copy.deepcopy(b), candidate=dict(snapshot_id='SYNTHETIC-SNAPSHOT', digest='c' * 64,
                                                      body=dict(plan=asdict(plan))))
        validate_work_item(work, validator_build='unit')
        work['snapshot']['body']['policy']['pickup_time_rule'] = PICKUP_TIME_RULE
        with self.assertRaises(ContractError):
            validate_work_item(work, validator_build='unit')


if __name__ == '__main__':
    unittest.main()
