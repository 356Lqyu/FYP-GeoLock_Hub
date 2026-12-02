"""Display-only road paths retained from the existing directed Dijkstra.

Synthetic graphs only. The paths must never change the matrix, its digest,
the search, the four planning methods or the worker's planning outcome.
"""
from copy import deepcopy
from decimal import Decimal
from tempfile import TemporaryDirectory
import unittest

from backend.routing.contract import ContractError
from backend.routing.road_network.graph_cache import GraphCache
from backend.routing.road_network.matrix import build_matrix, digest, freeze_graph
from backend.routing.service.errors import WorkerError
from backend.routing.service.flutter_response import planning_response
from backend.routing.service.journal import Journal
from backend.routing.service.planner_service import RoutingWorker
from backend.routing.service.validator_service import Validator
from backend.routing.snapshot import solve_bundle
from backend.routing.tests.service.test_graph_http import RoadRpc
from backend.routing.tests.service.test_worker_flow import (
    FakeDatabase, FakeGraph, FakeSession, GID, MID, REQ, SID)
from backend.routing.tests.test_snapshot import synthetic_bundle

NODES = ['101', '102', '103', '201', '202', '203', '204']
EDGES = [
    # 101 -> 102: two 2.0 km paths; the 3.0-minute one (via 202) must win.
    ('a1', '101', '201', 1.0, 2.0), ('a2', '201', '102', 1.0, 2.0),
    ('b1', '101', '202', 1.0, 1.5), ('b2', '202', '102', 1.0, 1.5),
    # 102 -> 103: equal distance AND time; the smaller edge-ID path wins
    # (('c1','c2') < ('d1',)).
    ('c1', '102', '203', 0.5, 1.0), ('c2', '203', '103', 0.5, 1.0),
    ('d1', '102', '103', 1.0, 2.0),
    # Returns and the remaining directions (one-way where it matters).
    ('r1', '103', '204', 1.2, 3.0), ('r2', '204', '101', 1.3, 2.5),
    ('r3', '102', '101', 2.5, 4.0), ('r4', '103', '102', 0.9, 1.2),
    ('r5', '201', '101', 1.0, 2.0), ('r6', '202', '101', 1.0, 1.5),
]


def graph(complete=True, nodes=NODES, edges=EDGES):
    return freeze_graph(
        nodes=list(nodes),
        edges=[dict(edge_id=e, source_node=s, target_node=t, road_km=km, travel_minutes=m)
               for e, s, t, km, m in edges],
        snapshot_id='SYNTHETIC-GRAPH', kind='SYNTHETIC_BENCHMARK', complete=complete,
        speed_profile='SYNTHETIC EXPLICIT EDGE TIMES')


class MatrixPathTests(unittest.TestCase):
    order = ['101', '102', '103']

    def test_matrix_is_byte_identical_with_and_without_paths(self):
        for order in (self.order, ['103', '101'], NODES, ['102']):
            plain = build_matrix(graph(), order)
            paths = {}
            with_paths = build_matrix(graph(), order, paths=paths)
            self.assertEqual(plain, with_paths)
            self.assertEqual(digest(plain), digest(with_paths))
            self.assertEqual(len(paths), len(order) * (len(order) - 1))

    def test_paths_are_the_selected_shortest_paths_with_tie_breaks(self):
        paths = {}
        build_matrix(graph(), self.order, paths=paths)
        self.assertEqual(paths[('101', '102')], ('b1', 'b2'))   # same km, faster
        self.assertEqual(paths[('102', '103')], ('c1', 'c2'))   # same km and time
        self.assertEqual(paths[('103', '101')], ('r1', 'r2'))
        self.assertEqual(paths[('101', '103')], ('b1', 'b2', 'c1', 'c2'))

    def test_every_path_is_continuous_and_reproduces_its_matrix_cell(self):
        edges = {e: (s, t, Decimal(str(km)), Decimal(str(m))) for e, s, t, km, m in EDGES}
        paths = {}
        matrix = build_matrix(graph(), NODES, paths=paths)
        index = {n: i for i, n in enumerate(NODES)}
        for (a, b), path in paths.items():
            self.assertTrue(path)
            self.assertEqual(edges[path[0]][0], a)
            self.assertEqual(edges[path[-1]][1], b)
            for left, right in zip(path, path[1:]):
                self.assertEqual(edges[left][1], edges[right][0])
            km = sum((edges[e][2] for e in path), Decimal(0))
            minutes = sum((edges[e][3] for e in path), Decimal(0))
            self.assertEqual(float(km), matrix['distance_km'][index[a]][index[b]])
            self.assertEqual(float(minutes), matrix['travel_minutes'][index[a]][index[b]])

    def test_collector_must_be_a_fresh_dict(self):
        for bad in ({('x', 'y'): ()}, [], 'paths'):
            with self.assertRaises(ContractError):
                build_matrix(graph(), self.order, paths=bad)

    def test_unusable_arcs_of_a_cropped_graph_get_no_path(self):
        paths = {}
        matrix = build_matrix(graph(complete=False), self.order, paths=paths)
        self.assertEqual(paths, {})
        self.assertTrue(all(s in {'AVAILABLE', 'MISSING'} for row in matrix['arc_status'] for s in row))

    def test_graph_cache_passes_paths_through_unchanged_matrix(self):
        with TemporaryDirectory() as folder:
            rpc = RoadRpc()
            plain = GraphCache(rpc, GID, folder).matrix(['101', '102'])
            paths = {}
            with_paths = GraphCache(rpc, GID, folder).matrix(['101', '102'], paths=paths)
        self.assertEqual(plain, with_paths)
        self.assertEqual(paths, {('101', '102'): ('1',), ('102', '101'): ('2',)})


def _strip_timing(value):
    if isinstance(value, dict):
        return {k: _strip_timing(v) for k, v in value.items()
                if not any(w in k for w in ('second', 'elapsed', 'wall', 'duration_ms'))}
    if isinstance(value, list):
        return [_strip_timing(v) for v in value]
    return value


class PlanningMethodTests(unittest.TestCase):
    def test_all_planning_methods_are_identical_on_matrices_built_with_and_without_paths(self):
        results = []
        for collect in (False, True):
            bundle = synthetic_bundle()
            matrix = build_matrix(graph(), ['101', '102', '103'], paths={} if collect else None)
            bundle['matrix']['distance_km'] = matrix['distance_km']
            bundle['matrix']['travel_minutes'] = matrix['travel_minutes']
            bundle['matrix']['arc_status'] = matrix['arc_status']
            comparison = solve_bundle({'snapshot': bundle['snapshot'], 'matrix': {'body': bundle['matrix']}}
                                      if 'body' not in bundle['matrix'] else bundle)
            results.append(_strip_timing(planning_response(bundle, comparison)['methods']))
        self.assertEqual(results[0], results[1])
        self.assertGreaterEqual(len(results[0]), 3)

    def test_each_of_the_four_methods_returns_the_same_plan(self):
        from dataclasses import asdict
        from backend.routing.planner.methods import METHODS
        from backend.routing.planner.problem import ExecutionConfig
        from backend.routing.snapshot import prepare_bundle
        self.assertEqual(set(METHODS), {'fcfs', 'nearest_neighbour', 'distance_only', 'proposed'})
        plans = []
        for collect in (False, True):
            bundle = synthetic_bundle()
            matrix = build_matrix(graph(), ['101', '102', '103'], paths={} if collect else None)
            for key in ('distance_km', 'travel_minutes', 'arc_status'):
                bundle['matrix'][key] = matrix[key]
            prepared = prepare_bundle(bundle)
            config = ExecutionConfig(**bundle['snapshot']['body']['policy']['execution'])
            plans.append({name: _strip_timing(asdict(method(prepared.snapshot, config)))
                          for name, method in METHODS.items()})
        self.assertEqual(plans[0], plans[1])


class PathGraph(FakeGraph):
    """FakeGraph whose matrix() supports the optional path collector."""
    def __init__(self, db, edge_ids=('11', '12')):
        super().__init__(db)
        self.edge_ids = edge_ids

    def matrix(self, nodes, *, profile=None, paths=None):
        matrix = super().matrix(nodes)
        if paths is not None:
            for a in matrix['node_order']:
                for b in matrix['node_order']:
                    if a != b:
                        paths[(a, b)] = tuple(self.edge_ids)
        return matrix


class PathDatabase(FakeDatabase):
    def __init__(self, fail=None):
        super().__init__()
        self.fail_with = fail
        self.stored = []

    def call(self, name, *args):
        if name == 'store_routing_matrix_paths':
            self.calls.append(name)
            self.stored.append(deepcopy(args))
            if self.fail_with is not None:
                raise self.fail_with
            return len(args[1])
        return super().call(name, *args)


class WorkerPathTests(unittest.TestCase):
    def run_worker(self, db, graph, events=None):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        journal = Journal(folder.name)
        worker = RoutingWorker(db, graph, Validator(db), journal,
                               observe=None if events is None else events.append)
        return worker, journal, worker.plan(FakeSession(db), SID, REQ)

    def baseline(self):
        db = FakeDatabase()
        return self.run_worker(db, FakeGraph(db))[2]

    def test_paths_are_journalled_and_uploaded_once_after_sealing(self):
        db = PathDatabase()
        worker, journal, result = self.run_worker(db, PathGraph(db))
        self.assertEqual(_strip_timing(result), _strip_timing(self.baseline()))
        order = db.bundle['matrix']['body']['node_order']
        expected = [[a, b, [11, 12]] for a in sorted(order) for b in sorted(order) if a != b]
        self.assertEqual(journal.get(SID, 'matrix_paths'), expected)
        self.assertEqual(db.stored, [(MID, expected)])
        self.assertEqual(journal.get(SID, 'matrix_paths_stored'), dict(matrix_id=MID, arcs=len(expected)))
        calls = db.calls
        self.assertLess(calls.index('seal_routing_snapshot'), calls.index('store_routing_matrix_paths'))
        self.assertLess(calls.index('read_routing_snapshot_bundle'), calls.index('store_routing_matrix_paths'))
        self.assertLess(calls.index('store_routing_matrix_paths'), calls.index('submit_routing_candidate'))
        # A completed retry neither re-plans nor uploads again (same journalled result).
        self.assertEqual(worker.plan(FakeSession(db), SID, REQ), result)
        self.assertEqual(len(db.stored), 1)

    def test_upload_failure_never_changes_the_planning_outcome(self):
        for error in (WorkerError('ROUTE_PATH_REJECTED', 422), RuntimeError('network'), TimeoutError()):
            db = PathDatabase(fail=error)
            events = []
            _, journal, result = self.run_worker(db, PathGraph(db), events)
            self.assertEqual(_strip_timing(result), _strip_timing(self.baseline()))
            self.assertEqual(result['outcome'], 'CANDIDATE_READY')
            self.assertIsNone(journal.get(SID, 'matrix_paths_stored'))
            self.assertIn('route_geometry_unavailable', [e['stage'] for e in events])

    def test_graphs_without_path_support_or_odd_edge_ids_upload_nothing(self):
        db = PathDatabase()
        _, journal, result = self.run_worker(db, FakeGraph(db))
        self.assertEqual(_strip_timing(result), _strip_timing(self.baseline()))
        self.assertEqual(db.stored, [])
        self.assertIsNone(journal.get(SID, 'matrix_paths'))
        db = PathDatabase()
        _, journal, result = self.run_worker(db, PathGraph(db, edge_ids=('e1', 'e2')))
        self.assertEqual(_strip_timing(result), _strip_timing(self.baseline()))
        self.assertEqual(db.stored, [])
        self.assertIsNone(journal.get(SID, 'matrix_paths'))

    def test_stored_matrix_is_unchanged_when_paths_are_collected(self):
        plain_db = FakeDatabase()
        self.run_worker(plain_db, FakeGraph(plain_db))
        path_db = PathDatabase()
        self.run_worker(path_db, PathGraph(path_db))
        self.assertEqual(plain_db.bundle['matrix']['body'], path_db.bundle['matrix']['body'])


if __name__ == '__main__':
    unittest.main()
