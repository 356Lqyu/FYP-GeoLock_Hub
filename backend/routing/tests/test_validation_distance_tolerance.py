"""Regression: CP-SAT reports its integer distance objective as a double.

KLSEL snapshot 17d4ace2 (29 Nov 2026): CP-SAT returned 3163510.0000000005 mm for a
route whose independently summed directed arcs are exactly 3163510 mm, so the exact
comparison rejected an optimal plan. The validator now accepts the same 0.000001 mm
absolute tolerance it already uses for distance bounds, and nothing wider.
Synthetic data only; the matrix distances are copied from that snapshot.
"""
from dataclasses import replace
import unittest

from backend.routing.planner.methods import proposed
from backend.routing.snapshot import prepare_bundle
from backend.routing.tests.test_snapshot import synthetic_bundle
from backend.routing.validator.validation import validate_plan

# Node order: depot 101, then the two pickups 102 and 103 (KLSEL depot, "Test Rice", "Test").
KLSEL_KM = [[0.0, 0.95783, 1.56717], [0.95783, 0.0, 0.64633], [1.55935, 0.65945, 0.0]]
KLSEL_MIN = [[0.0, 2.0024, 2.193], [2.0024, 0.0, 1.5512], [2.0164, 1.3887, 0.0]]


class DistanceToleranceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        bundle = synthetic_bundle()
        bundle['matrix']['body']['distance_km'] = KLSEL_KM
        bundle['matrix']['body']['travel_minutes'] = KLSEL_MIN
        cls.snapshot = prepare_bundle(bundle).snapshot
        cls.plan = proposed(cls.snapshot)

    def violations(self, reported):
        result = validate_plan(self.snapshot, replace(self.plan, secondary_objective_scaled=reported))
        return result, [code for code, _ in result.violations]

    def test_fixture_reproduces_the_klsel_route_distance(self):
        result = validate_plan(self.snapshot, self.plan)
        self.assertTrue(result.valid, result.violations)
        self.assertEqual(result.metrics['served_count'], 2)
        self.assertEqual(result.metrics['total_travel_distance_scaled'], 3163510)

    def test_klsel_one_ulp_float_objective_is_accepted(self):
        result, codes = self.violations(3163510.0000000005)
        self.assertNotIn('OPTIMIZATION_DISTANCE', codes)
        self.assertTrue(result.valid, result.violations)

    def test_exact_and_boundary_values_are_accepted(self):
        for reported in (3163510, 3163510.0, 3163509.9999999995, 3163510.000001, 3163509.999999):
            with self.subTest(reported=reported):
                result, codes = self.violations(reported)
                self.assertNotIn('OPTIMIZATION_DISTANCE', codes)
                self.assertTrue(result.valid, result.violations)

    def test_values_beyond_the_tolerance_are_rejected(self):
        for reported in (3163511, 3163509, 3163510.000002, 3163509.999998, 3163510.01, 3163520, 0, -3163510):
            with self.subTest(reported=reported):
                result, codes = self.violations(reported)
                self.assertIn('OPTIMIZATION_DISTANCE', codes)
                self.assertFalse(result.valid)

    def test_non_finite_values_are_rejected(self):
        for reported in (float('nan'), float('inf'), float('-inf')):
            with self.subTest(reported=reported):
                result, codes = self.violations(reported)
                self.assertIn('OPTIMIZATION_DISTANCE', codes)
                self.assertFalse(result.valid)

    def test_route_distance_itself_is_still_recomputed_from_arcs(self):
        # A wrong matrix-derived distance cannot hide behind the tolerance: changing the
        # recorded route arcs changes the independent sum, and the old objective fails.
        bundle = synthetic_bundle()
        km = [row[:] for row in KLSEL_KM]
        km[0][1] += 0.001  # one metre longer depot -> first pickup
        bundle['matrix']['body']['distance_km'] = km
        bundle['matrix']['body']['travel_minutes'] = KLSEL_MIN
        other = prepare_bundle(bundle).snapshot
        result = validate_plan(other, replace(self.plan, snapshot_sha256=other.sha256))
        self.assertIn('OPTIMIZATION_DISTANCE', [code for code, _ in result.violations])


if __name__ == '__main__':
    unittest.main()
