// Synthetic offline UI tests. No live planning, maps service or database access.
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/routing/proposed_route_view.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';

Map<String, dynamic> stop(int n) => {
  'task_id': 't$n',
  'road_node_id': '${100 + n}',
  'location_id': 'location$n',
  'cumulative_load_kg': n == 1 ? 50 : 20,
};
Map<String, dynamic> candidate({
  String status = 'ATTESTED',
  String outcome = 'CANDIDATE_READY',
  Map<String, Object?> cost = const {},
  String coverage = 'PARTIAL',
  String optimisation = 'FEASIBLE_UNPROVEN',
  String unservedId = 't3',
  String reason = 'CAPACITY_LIMIT',
}) => {
  'kind': 'ADVISORY_CANDIDATE',
  'ngo_id': 'ngo',
  'snapshot_id': 'snapshot',
  'candidate_id': 'candidate',
  'dispatch_authority_issued': false,
  'validation_status': status,
  'outcome': outcome,
  'methods': [
    for (final method in [
      'fcfs',
      'nearest_neighbour',
      'distance_only',
      'proposed',
    ])
      {
        'method': method,
        'validation': {
          'valid': true,
          'feasible': true,
          'metrics': {
            'total_travel_km': 12,
            'total_route_minutes': 45,
            'served_pickup_task_count': 2,
            if (method == 'proposed') ...cost,
          },
        },
        'plan': {
          'method': method,
          'status': coverage,
          'optimization_status': optimisation,
          'dispatch_authority_issued': false,
          'unserved_tasks': [if (coverage == 'PARTIAL') unservedId],
          'unserved_reasons': [
            if (coverage == 'PARTIAL') [unservedId, reason],
          ],
          'routes': [
            for (var n = 1; n <= 2; n++)
              {
                'vehicle_id': 'v$n',
                'start_node_id': '100',
                'end_node_id': '100',
                'departure_us': 0,
                'return_us': n == 1 ? 1500000000 : 1200000000,
                'stops': [stop(n)],
              },
          ],
        },
      },
  ],
  'presentation': {
    'version': 'geolock.proposed-display.v1',
    'snapshot_id': 'snapshot',
    'geometry_status': 'UNAVAILABLE',
    'routes': [
      for (var n = 1; n <= 2; n++)
        {
          'vehicle_id': 'v$n',
          'vehicle_label': 'Pilot vehicle $n',
          'total_distance_km': n == 1 ? 7 : 5,
          'total_load_kg': n == 1 ? 50 : 20,
          'pickup_location_count': 1,
          'depot': {'road_node_id': '100', 'latitude': 3.0, 'longitude': 101.0},
          'stops': [
            {
              ...stop(n),
              'latitude': 3.0 + n / 100,
              'longitude': 101.0 + n / 100,
            },
          ],
        },
    ],
  },
};
List<Map<String, dynamic>> tasks() => [
  for (var n = 1; n <= 3; n++) {'task_id': 't$n', 'title': 'Donation $n'},
];

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets(
    'only Proposed cards show exact summaries and selectable numbered marker maps',
    (tester) async {
      Set<Marker> observed = {};
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProposedRouteView(
                candidate: candidate(),
                fleet: const [],
                tasks: [
                  ...tasks().where((task) => task['task_id'] != 't1'),
                  {
                    'task_id': 't1',
                    'title': 'Donation 1',
                    'source_type': 'HUB_BATCH',
                    'load_kg': 50,
                    'listing_id': 'a172c340-1623-469e-8b62-11487c2db902',
                  },
                ],
                descriptions: {
                  't1': {'pickup_address': 'Address 1'},
                  't2': {'pickup_address': 'Address 2'},
                },
                mapBuilder: (markers) {
                  observed = markers;
                  return const SizedBox(
                    height: 40,
                    child: Text('Offline marker map'),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Proposed route'), findsOneWidget);
      expect(find.text('Estimated Operating Cost'), findsNothing);
      for (final label in ['fcfs', 'nearest_neighbour', 'distance_only']) {
        expect(find.textContaining(label), findsNothing);
      }
      expect(find.text('Pilot vehicle 1'), findsOneWidget);
      expect(find.text('7.00 km'), findsOneWidget);
      expect(find.text('25.00 min'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('proposed-stop-0-0')),
          matching: find.text('50.00 kg'),
        ),
        findsOneWidget,
      );
      expect(find.text('Donation 1'), findsOneWidget);
      expect(find.text('Address 1'), findsOneWidget);
      expect(find.text('Hub Collection'), findsOneWidget);
      expect(find.text('LS-A172C340'), findsOneWidget);
      expect(find.text('Stop 1'), findsNWidgets(2));
      expect(find.text('Ready for review'), findsOneWidget);
      expect(find.text('Partial coverage'), findsOneWidget);
      expect(find.text('This proposal is not yet authorized.'), findsOneWidget);
      expect(find.text('Feasible, optimality unconfirmed'), findsOneWidget);
      expect(find.text('Optimal'), findsNothing);
      expect(
        find.textContaining('Includes 2 of 3 admitted pickup tasks.'),
        findsOneWidget,
      );
      expect(find.text('Unserved Pickups (1)'), findsOneWidget);
      expect(find.text('Donation 3'), findsOneWidget);
      // Unserved pickups show the My Claims HB/DN reference, never a task UUID.
      expect(find.text('Reference unavailable'), findsOneWidget);
      expect(find.textContaining('Ref. t3'), findsNothing);
      expect(find.text('Vehicle capacity limit.'), findsOneWidget);
      for (final status in [
        'CANDIDATE_READY',
        'PARTIAL',
        'ATTESTED',
        'FEASIBLE_UNPROVEN',
      ]) {
        expect(find.textContaining(status), findsNothing);
      }
      expect(find.byType(ProposedRouteMap), findsNothing);
      expect(find.text('Map selected'), findsNothing);
      final firstMap = find.byKey(const ValueKey('select-route-map-0'));
      await tester.ensureVisible(firstMap);
      await tester.tap(firstMap);
      await tester.pumpAndSettle();
      expect(find.text('Hide map'), findsOneWidget);
      expect(observed.map((m) => m.markerId.value).toSet(), {
        'depot',
        'pickup-1',
      });
      expect(
        observed.singleWhere((m) => m.markerId.value == 'pickup-1').position,
        const LatLng(3.01, 101.01),
      );
      expect(
        observed
            .singleWhere((m) => m.markerId.value == 'pickup-1')
            .infoWindow
            .title,
        '1. Donation 1',
      );
      // One message only, from the map itself (none in the markers-only seam).
      expect(find.text('Pickup and depot markers only.'), findsNothing);
      await tester.ensureVisible(
        find.byKey(const ValueKey('select-route-map-1')),
      );
      await tester.tap(find.byKey(const ValueKey('select-route-map-1')));
      await tester.pumpAndSettle();
      expect(
        observed.singleWhere((m) => m.markerId.value == 'pickup-1').position,
        const LatLng(3.02, 101.02),
      );
      expect(find.byType(ProposedRouteMap), findsOneWidget);
      final secondMap = find.byKey(const ValueKey('select-route-map-1'));
      await tester.ensureVisible(secondMap);
      await tester.tap(secondMap);
      await tester.pumpAndSettle();
      expect(find.byType(ProposedRouteMap), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('coverage follows the plan, independently of optimality', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 750));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const reference = 'ed7f7221-1623-469e-8b62-11487c2db902';
    Widget page(Map<String, dynamic> result) => MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProposedRouteView(
            candidate: result,
            fleet: const [],
            tasks: tasks(),
            mapBuilder: (_) => const SizedBox(),
          ),
        ),
      ),
    );
    await tester.pumpWidget(
      page(
        candidate(
          optimisation: 'OPTIMAL',
          unservedId: reference,
          reason: 'PARTIAL',
        ),
      ),
    );
    expect(find.text('Optimal'), findsOneWidget);
    expect(find.text('Partial coverage'), findsOneWidget);
    expect(find.text('Full coverage'), findsNothing);
    expect(find.textContaining('ed7f7221'), findsNothing);
    expect(find.text('Reference unavailable'), findsOneWidget);
    expect(find.textContaining(reference), findsNothing);
    expect(find.text('Not included in this proposal.'), findsOneWidget);
    expect(find.text('Vehicle capacity limit.'), findsNothing);
    final summary = find.byKey(const Key('proposal-summary'));
    expect(
      find.descendant(of: summary, matching: find.text('2')),
      findsNWidgets(2),
    );
    expect(
      find.descendant(of: summary, matching: find.text('1')),
      findsOneWidget,
    );

    await tester.pumpWidget(
      page(candidate(coverage: 'COMPLETE', optimisation: 'OPTIMAL')),
    );
    expect(find.text('Full coverage'), findsOneWidget);
    expect(
      find.text('All admitted pickup tasks are included.'),
      findsOneWidget,
    );
    expect(find.textContaining('Unserved Pickups ('), findsNothing);
    expect(
      find.descendant(of: summary, matching: find.text('0')),
      findsOneWidget,
    );

    await tester.pumpWidget(
      page(candidate(status: 'PENDING', coverage: 'COMPLETE')),
    );
    expect(find.text('Full coverage'), findsNothing);
    expect(find.text('Route checks are unconfirmed.'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows one MYR estimate for both proposed vehicles', (
    tester,
  ) async {
    const metrics = {
      'fixed_cost': 20,
      'distance_cost': 15.126,
      'total_cost': 35.126,
    };
    Widget page(Map<String, dynamic> result) => MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ProposedRouteView(
            candidate: result,
            fleet: const [
              {'vehicle_id': 'v1', 'fixed_cost_rm': 500},
              {'vehicle_id': 'v2', 'fixed_cost_rm': 500},
            ],
            tasks: tasks(),
            mapBuilder: (_) => const SizedBox(),
          ),
        ),
      ),
    );
    final heading = find.text('Estimated Operating Cost');
    await tester.pumpWidget(page(candidate(cost: metrics)));
    expect(heading, findsOneWidget);
    expect(find.text('Across 2 vehicles'), findsOneWidget);
    expect(find.text('RM 20.00'), findsOneWidget);
    expect(find.text('RM 15.13'), findsOneWidget);
    expect(find.text('RM 35.13'), findsOneWidget);
    expect(
      find.text('Based on configured vehicle rates. Actual expenses may vary.'),
      findsOneWidget,
    );

    await tester.pumpWidget(
      page(candidate(cost: {...metrics, 'total_cost': null})),
    );
    expect(heading, findsNothing);
    await tester.pumpWidget(page(candidate(status: 'PENDING', cost: metrics)));
    expect(heading, findsNothing);
  });

  testWidgets('mismatched display snapshot cannot provide map coordinates', (
    tester,
  ) async {
    final result = candidate();
    (result['presentation'] as Map)['snapshot_id'] = 'other-snapshot';
    var maps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProposedRouteView(
              candidate: result,
              fleet: const [],
              tasks: tasks(),
              mapBuilder: (_) {
                maps++;
                return const SizedBox();
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(maps, 0);
    expect(
      find.text('Map coordinates unavailable for this proposal.'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'invalid coordinates are omitted, never replaced with zero or lines',
    () {
      expect(routingPoint({'latitude': double.nan, 'longitude': 101}), isNull);
      expect(routingPoint({'latitude': 91, 'longitude': 101}), isNull);
      expect(
        proposedMarkers({
          'depot': {},
          'stops': [
            {'latitude': null, 'longitude': null},
          ],
        }, {}),
        isEmpty,
      );
    },
  );

  test(
    'pending saved result display preserves IDs and never calls planning or database writes',
    () async {
      final saved = {
        'request_id': '00000000-0000-4000-8000-000000000001',
        'snapshot_id': '00000000-0000-4000-8000-000000000002',
        'status': 'pending',
        'vehicle_ids': ['v1'],
        'policy_id': 'policy',
      };
      SharedPreferences.setMockInitialValues({
        'ngo_planning_request_ngo': jsonEncode(saved),
      });
      var reads = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (_, _) async => throw StateError('No database operation expected'),
        planner: (_) async => throw StateError('No planning expected'),
        savedPlanner: (body) async {
          reads++;
          expect(body, {
            'request_id': saved['request_id'],
            'snapshot_id': saved['snapshot_id'],
          });
          return {
            ...candidate(),
            'snapshot_id': saved['snapshot_id'],
            'saved_result_display_only': true,
          };
        },
      );
      final result = await repo.readSavedPlanning(expected: saved);
      expect(result['candidate_id'], 'candidate');
      expect(reads, 1);
      await expectLater(repo.clearFinishedPlanning(), throwsStateError);
      expect(await repo.pendingPlanning(), saved);
    },
  );

  test('invalid request IDs never contact the saved-result reader', () async {
    SharedPreferences.setMockInitialValues({
      'ngo_planning_request_ngo': jsonEncode({
        'request_id': 'original-request',
        'snapshot_id': 'snapshot',
        'status': 'pending',
      }),
    });
    var calls = 0;
    final repo = NgoRoutingRepository(
      identity: () => 'ngo',
      rpc: (_, _) async {
        calls++;
        return {};
      },
      savedPlanner: (_) async {
        calls++;
        return {};
      },
      planner: (_) async {
        calls++;
        return {};
      },
    );
    await expectLater(
      repo.readSavedPlanning(
        expected: {'request_id': 'original-request', 'snapshot_id': 'snapshot'},
      ),
      throwsStateError,
    );
    expect(calls, 0);
  });

  test(
    'changed request and mismatched results keep the pending guard',
    () async {
      const saved = {
        'request_id': '00000000-0000-4000-8000-000000000001',
        'snapshot_id': '00000000-0000-4000-8000-000000000002',
        'status': 'pending',
      };
      const otherId = '00000000-0000-4000-8000-000000000003';
      SharedPreferences.setMockInitialValues({
        'ngo_planning_request_ngo': jsonEncode(saved),
      });
      var reads = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (_, _) async => fail('Unexpected database operation'),
        planner: (_) async => fail('Unexpected planning'),
        savedPlanner: (_) async {
          reads++;
          return reads == 1
              ? {
                  ...candidate(),
                  'snapshot_id': otherId,
                  'saved_result_display_only': true,
                }
              : {
                  'ngo_id': 'ngo',
                  'snapshot_id': saved['snapshot_id'],
                  'kind': 'DATABASE_AUTHORIZATION_RECEIPT',
                  'authorization': {
                    'route_ids': ['committed-route'],
                  },
                };
        },
      );
      await expectLater(
        repo.readSavedPlanning(expected: {...saved, 'request_id': otherId}),
        throwsStateError,
      );
      expect(reads, 0);
      for (var read = 0; read < 2; read++) {
        await expectLater(
          repo.readSavedPlanning(expected: saved),
          throwsFormatException,
        );
        await expectLater(repo.clearFinishedPlanning(), throwsStateError);
        expect(await repo.pendingPlanning(), saved);
      }
      expect(reads, 2);
    },
  );
}
