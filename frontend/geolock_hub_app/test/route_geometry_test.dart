// Offline tests for verified road geometry. Synthetic data only: no platform
// map, Directions API, Supabase project or routing worker is contacted.
import 'dart:async';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/proposed_route_view.dart';
import 'package:geolock_hub_app/routing/route_geometry.dart';
import 'proposed_route_view_test.dart' as proposed;
import 'route_details_presentation_test.dart' as fixtures;

Map<String, dynamic> leg(
  int seq,
  String kind,
  String status, {
  String? from,
  String? to,
  List<List<num>>? points,
}) => {
  'seq': seq,
  'kind': kind,
  'status': status,
  'from_task_id': from,
  'to_task_id': to,
  if (status == 'VERIFIED') ...{
    'distance_km': 2,
    'travel_minutes': 5,
    'points':
        points ??
        [
          [3.0 + seq / 100, 101.0],
          [3.005 + seq / 100, 101.002],
          [3.01 + seq / 100, 101.0],
        ],
  },
};

/// Active route legs: one travelled, two remaining, return.
List<Map<String, dynamic>> activeLegs({String second = 'VERIFIED'}) => [
  leg(1, 'TRAVELLED', 'VERIFIED', to: 'task-0'),
  leg(2, 'REMAINING', second, from: 'task-0', to: 'task-1'),
  leg(3, 'REMAINING', 'VERIFIED', from: 'task-1', to: 'task-2'),
  leg(4, 'RETURN', 'VERIFIED', from: 'task-2'),
];

Map<String, dynamic> routeRow(List<Map<String, dynamic>> legs) => {
  'contract': routeGeometryContract,
  'ngo_id': 'synthetic-ngo',
  'route_id': 'synthetic-route',
  'geometry_status': 'PARTIAL',
  'legs': legs,
};

String? geometryNote(RouteGeometry? geometry, {required bool loading}) =>
    routeGeometryMessage(
      routeGeometryState(geometry, loading: loading, failed: false),
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('model and polylines', () {
    test('verified legs become road polylines styled by leg kind', () {
      final geometry = RouteGeometry.fromLegs(activeLegs());
      final lines = {
        for (final p in routePolylines(geometry, primary: Colors.teal))
          p.polylineId.value: p,
      };
      expect(lines.keys, {'leg-1', 'leg-2', 'leg-3', 'leg-4'});
      expect(lines['leg-1']!.color, travelledLegColor);
      expect(lines['leg-1']!.patterns, isEmpty);
      for (final id in ['leg-2', 'leg-3']) {
        expect(lines[id]!.color, Colors.teal);
        expect(lines[id]!.patterns, isEmpty);
      }
      expect(lines['leg-4']!.color, Colors.teal);
      expect(lines['leg-4']!.patterns, isNotEmpty);
      // Exactly the database's road points, never a substituted line.
      expect(lines['leg-2']!.points, const [
        LatLng(3.02, 101.0),
        LatLng(3.025, 101.002),
        LatLng(3.03, 101.0),
      ]);
      expect(geometry.allDrawn, isTrue);
      expect(geometryNote(geometry, loading: false), isNull);
    });

    test('hidden, unavailable and malformed legs are never drawn', () {
      final legs = [
        leg(1, 'REMAINING', 'HIDDEN', to: 'task-0'),
        leg(2, 'REMAINING', 'UNAVAILABLE', from: 'task-0', to: 'task-1'),
        leg(
          3,
          'REMAINING',
          'VERIFIED',
          from: 'task-1',
          to: 'task-2',
          points: [
            [3.0, 101.0],
            [95.0, 101.0],
          ],
        ),
        leg(
          4,
          'RETURN',
          'VERIFIED',
          from: 'task-2',
          points: [
            [3.0, 101.0],
          ],
        ),
        // A hidden leg that (wrongly) carries points is still not drawn.
        {...leg(5, 'REMAINING', 'VERIFIED'), 'status': 'HIDDEN'},
      ];
      final geometry = RouteGeometry.fromLegs(legs);
      expect(routePolylines(geometry, primary: Colors.teal), isEmpty);
      expect(geometry.legs[2].status, 'UNAVAILABLE');
      expect(geometry.legs[2].points, isEmpty);
      expect(geometry.legs[4].points, isEmpty);
      expect(geometry.drawnPoints, isEmpty);
      expect(geometryNote(geometry, loading: false), 'Road path is hidden.');
    });

    test('notes describe partial, unavailable and loading geometry', () {
      expect(
        geometryNote(
          RouteGeometry.fromLegs(activeLegs(second: 'HIDDEN')),
          loading: false,
        ),
        'Part of the road path is hidden.',
      );
      expect(
        geometryNote(
          RouteGeometry.fromLegs(activeLegs(second: 'UNAVAILABLE')),
          loading: false,
        ),
        'Part of the road path is unavailable.',
      );
      expect(geometryNote(null, loading: false), 'Road path unavailable.');
      expect(
        geometryNote(
          RouteGeometry.fromLegs([leg(1, 'REMAINING', 'UNAVAILABLE')]),
          loading: false,
        ),
        'Road path unavailable.',
      );
      expect(geometryNote(null, loading: true), 'Loading road path...');
    });

    test('bounds cover markers and every drawn road point', () {
      final geometry = RouteGeometry.fromLegs([
        leg(
          1,
          'REMAINING',
          'VERIFIED',
          points: [
            [3.0, 101.0],
            [3.2, 100.8],
            [3.1, 101.1],
          ],
        ),
      ]);
      final bounds = routeBounds([
        const LatLng(3.05, 101.05),
        ...geometry.drawnPoints,
      ])!;
      expect(bounds.southwest, const LatLng(3.0, 100.8));
      expect(bounds.northeast, const LatLng(3.2, 101.1));
      expect(routeBounds([const LatLng(3, 101)]), isNull);
      expect(routeBounds([const LatLng(3, 101), const LatLng(3, 101)]), isNull);
    });
  });

  group('repository', () {
    test('route geometry is owner-scoped and bound to the route', () async {
      final calls = <(String, Map<String, dynamic>)>[];
      Object? response = routeRow(activeLegs());
      final repository = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          calls.add((name, params));
          return response;
        },
      );
      final geometry = await repository.routeGeometry('synthetic-route');
      expect(calls.single.$1, 'get_my_route_geometry');
      expect(calls.single.$2, {'p_route': 'synthetic-route'});
      expect(geometry.legs, hasLength(4));
      for (final bad in [
        {...routeRow(activeLegs()), 'route_id': 'other-route'},
        {...routeRow(activeLegs()), 'contract': 'geolock.ngo-routing.v1'},
        {...routeRow(activeLegs()), 'ngo_id': 'other-ngo'},
        {...routeRow(activeLegs()), 'legs': 'x'},
        'not a map',
      ]) {
        response = bad;
        await expectLater(
          repository.routeGeometry('synthetic-route'),
          throwsA(isA<FormatException>()),
        );
      }
    });

    test(
      'candidate geometry is keyed by vehicle and refuses other NGOs',
      () async {
        var owner = 'synthetic-ngo';
        final repository = NgoRoutingRepository(
          identity: () => owner,
          rpc: (name, params) async {
            expect(name, 'get_my_candidate_geometry');
            expect(params, {'p_candidate': 'candidate'});
            return {
              'contract': candidateGeometryContract,
              'ngo_id': 'synthetic-ngo',
              'candidate_id': 'candidate',
              'routes': [
                {
                  'vehicle_id': 'v1',
                  'legs': [
                    leg(1, 'PLANNED', 'VERIFIED', to: 't1'),
                    leg(2, 'RETURN', 'VERIFIED', from: 't1'),
                  ],
                },
              ],
            };
          },
        );
        final routes = await repository.candidateGeometry('candidate');
        expect(routes.keys, ['v1']);
        expect(routes['v1']!.stopOrder, ['t1']);
        owner = 'other-ngo';
        await expectLater(
          repository.candidateGeometry('candidate'),
          throwsA(anything),
        );
      },
    );

    test('signed-out reads are refused before any RPC', () async {
      final repository = NgoRoutingRepository(
        identity: () => null,
        rpc: (name, params) async => fail('No RPC while signed out'),
      );
      await expectLater(
        repository.routeGeometry('synthetic-route'),
        throwsStateError,
      );
    });
  });

  group('ProposedRouteMap', () {
    final route = {
      'depot': {'latitude': 3.0, 'longitude': 101.0},
      'stops': [
        {'task_id': 'task-0', 'latitude': 3.01, 'longitude': 101.01},
      ],
    };

    Future<void> pump(WidgetTester tester, Widget child) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: child)),
      ),
    );

    testWidgets('draws verified polylines with depot and numbered markers', (
      tester,
    ) async {
      Set<Polyline> lines = {};
      Set<Marker> markers = {};
      await pump(
        tester,
        ProposedRouteMap(
          route: route,
          geometryLoader: () async => RouteGeometry.fromLegs([
            leg(1, 'REMAINING', 'VERIFIED', to: 'task-0'),
            leg(2, 'RETURN', 'VERIFIED', from: 'task-0'),
          ]),
          geometryMapBuilder: (m, p) {
            markers = m;
            lines = p;
            return const SizedBox(height: 40);
          },
        ),
      );
      expect(find.text('Loading road path...'), findsOneWidget);
      expect(lines, isEmpty);
      await tester.pumpAndSettle();
      expect(lines.map((p) => p.polylineId.value).toSet(), {'leg-1', 'leg-2'});
      expect(markers.map((m) => m.markerId.value).toSet(), {
        'depot',
        'pickup-1',
        // Where the verified leg into task-0 meets the road (its last point).
        'road-access-1',
      });
      // The fixture builds the point as 3.0 + 2/100 (= 3.0199999999999996 in
      // floating point), so compare with a tolerance far below a metre.
      final roadAccess = markers
          .singleWhere((m) => m.markerId.value == 'road-access-1')
          .position;
      expect(roadAccess.latitude, closeTo(3.02, 1e-9));
      expect(roadAccess.longitude, closeTo(101.0, 1e-9));
      expect(
        markers
            .singleWhere((m) => m.markerId.value == 'depot')
            .infoWindow
            .title,
        'NGO depot — start and return',
      );
      expect(find.byKey(const Key('route-geometry-note')), findsNothing);
    });

    testWidgets('a missing path keeps markers and draws nothing', (
      tester,
    ) async {
      for (final loader in <Future<RouteGeometry?> Function()>[
        () async => null,
        () async => RouteGeometry.fromLegs([
          leg(1, 'REMAINING', 'UNAVAILABLE', to: 'task-0'),
          leg(2, 'RETURN', 'UNAVAILABLE', from: 'task-0'),
        ]),
      ]) {
        Set<Polyline>? lines;
        Set<Marker> markers = {};
        await pump(
          tester,
          ProposedRouteMap(
            key: UniqueKey(),
            route: route,
            geometryLoader: loader,
            geometryMapBuilder: (m, p) {
              markers = m;
              lines = p;
              return const SizedBox(height: 40);
            },
          ),
        );
        await tester.pumpAndSettle();
        expect(lines, isEmpty);
        expect(markers, hasLength(2));
        expect(find.text('Road path unavailable.'), findsOneWidget);
      }
    });

    testWidgets('the markers-only seam never reads geometry', (tester) async {
      var reads = 0;
      await pump(
        tester,
        ProposedRouteMap(
          route: route,
          mapBuilder: (_) => const Text('Offline marker map'),
          geometryLoader: () async {
            reads++;
            return null;
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(reads, 0);
      expect(find.text('Offline marker map'), findsOneWidget);
    });

    testWidgets('a changed route clears the old path and reads it again', (
      tester,
    ) async {
      Set<Polyline> lines = {};
      var reads = 0;
      Widget map(String key, String status) => ProposedRouteMap(
        route: route,
        geometryKey: key,
        geometryLoader: () async {
          reads++;
          return RouteGeometry.fromLegs([
            leg(1, 'REMAINING', status, to: 'task-0'),
          ]);
        },
        geometryMapBuilder: (_, p) {
          lines = p;
          return const SizedBox(height: 40);
        },
      );
      await pump(tester, map('a', 'VERIFIED'));
      await tester.pumpAndSettle();
      expect(lines, hasLength(1));
      await pump(tester, map('b', 'HIDDEN'));
      await tester.pump();
      expect(lines, isEmpty, reason: 'old path cleared while re-reading');
      await tester.pumpAndSettle();
      expect(reads, 2);
      expect(lines, isEmpty);
      expect(find.text('Road path is hidden.'), findsOneWidget);
    });

    testWidgets('a late response for a disposed map is ignored', (
      tester,
    ) async {
      Set<Polyline> lines = {};
      await pump(
        tester,
        ProposedRouteMap(
          route: route,
          geometryKey: 'old',
          geometryLoader: () async {
            await Future<void>.delayed(const Duration(seconds: 1));
            return RouteGeometry.fromLegs([leg(1, 'REMAINING', 'VERIFIED')]);
          },
          geometryMapBuilder: (_, p) {
            lines = p;
            return const SizedBox(height: 40);
          },
        ),
      );
      await pump(tester, const SizedBox());
      await tester.pump(const Duration(seconds: 2));
      expect(lines, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  group('Proposed Route Details', () {
    Map<String, RouteGeometry> geometries({String order = 't1'}) => {
      for (var n = 1; n <= 2; n++)
        'v$n': RouteGeometry.fromLegs([
          leg(1, 'PLANNED', 'VERIFIED', to: n == 1 ? order : 't$n'),
          leg(2, 'RETURN', 'VERIFIED', from: n == 1 ? order : 't$n'),
        ]),
    };

    Future<Set<Polyline>> open(
      WidgetTester tester,
      Future<Map<String, RouteGeometry>> Function() loader,
    ) async {
      Set<Polyline> lines = {};
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProposedRouteView(
                candidate: proposed.candidate(),
                fleet: const [],
                tasks: proposed.tasks(),
                geometryLoader: loader,
                geometryMapBuilder: (_, p) {
                  lines = p;
                  return const SizedBox(height: 40, child: Text('Road map'));
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final button = find.byKey(const ValueKey('select-route-map-0'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      return lines;
    }

    testWidgets('draws the vehicle path; summaries are unchanged', (
      tester,
    ) async {
      var reads = 0;
      final lines = await open(tester, () async {
        reads++;
        return geometries();
      });
      expect(lines.map((p) => p.polylineId.value).toSet(), {'leg-1', 'leg-2'});
      expect(find.text('Pickup and depot markers only.'), findsNothing);
      expect(find.text('7.00 km'), findsOneWidget);
      expect(find.text('25.00 min'), findsOneWidget);
      // Second vehicle reuses the same read.
      final second = find.byKey(const ValueKey('select-route-map-1'));
      await tester.ensureVisible(second);
      await tester.tap(second);
      await tester.pumpAndSettle();
      expect(reads, 1);
    });

    testWidgets('legs in a different stop order are not drawn', (tester) async {
      final lines = await open(tester, () async => geometries(order: 't9'));
      expect(lines, isEmpty);
      expect(find.text('Road path unavailable.'), findsOneWidget);
    });
  });

  group('Active Route Details', () {
    Future<(Set<Polyline>, List<String>)> pumpDetail(
      WidgetTester tester,
      Future<RouteGeometry> Function(String) loader, {
      Size size = const Size(1200, 5000),
      double textScale = 1,
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final data = fixtures.fixture();
      final calls = <String>[];
      Set<Polyline> lines = {};
      final repository = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          calls.add(name);
          if (name == 'get_my_authorized_route') return data;
          if (name == 'get_my_claim_cards_v2') {
            return fixtures.activeClaimCards(data);
          }
          if (name == 'get_claimed_listing_detail') return {};
          fail('Unexpected RPC: $name');
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: NgoRouteDetailPage(
            routeId: 'synthetic-route',
            repository: repository,
            routeGeometryLoader: loader,
            geometryMapBuilder: (_, p) {
              lines = p;
              return const SizedBox(height: 40, child: Text('Road map'));
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      return (lines, calls);
    }

    testWidgets('verified geometry is drawn and route facts are preserved', (
      tester,
    ) async {
      final requested = <String>[];
      final (lines, _) = await pumpDetail(tester, (route) async {
        requested.add(route);
        return RouteGeometry.fromLegs(activeLegs());
      });
      expect(requested, ['synthetic-route']);
      expect(lines, hasLength(4));
      final summary = find.byKey(const Key('route-summary'));
      for (final text in ['8.11 km', '44.41 min', '77 kg']) {
        expect(
          find.descendant(of: summary, matching: find.text(text)),
          findsOneWidget,
        );
      }
    });

    testWidgets('hidden legs: markers stay, no line, privacy note', (
      tester,
    ) async {
      final (lines, _) = await pumpDetail(
        tester,
        (_) async => RouteGeometry.fromLegs(activeLegs(second: 'HIDDEN')),
      );
      expect(lines.map((p) => p.polylineId.value).toSet(), {
        'leg-1',
        'leg-3',
        'leg-4',
      });
      expect(find.text('Part of the road path is hidden.'), findsOneWidget);
    });

    testWidgets('old routes without stored paths show markers only', (
      tester,
    ) async {
      final (lines, _) = await pumpDetail(
        tester,
        (_) async => RouteGeometry.fromLegs([
          leg(1, 'REMAINING', 'UNAVAILABLE', to: 'task-0'),
          leg(2, 'RETURN', 'UNAVAILABLE', from: 'task-0'),
        ]),
      );
      expect(lines, isEmpty);
      expect(find.text('Road map'), findsOneWidget);
    });

    for (final size in [const Size(320, 640), const Size(360, 740)]) {
      testWidgets(
        'small Android screen ${size.width.toInt()} px at 130% text',
        (tester) async {
          await pumpDetail(
            tester,
            (_) async =>
                RouteGeometry.fromLegs(activeLegs(second: 'UNAVAILABLE')),
            size: size,
            textScale: 1.3,
          );
          // The detail page is a lazy ListView: on a 320 px screen at 130 %
          // text the map card starts below the viewport and cache extent, so
          // it is not built until scrolled to. Scroll the page itself (not a
          // nested scrollable) until the note is built and visible.
          final note = find.byKey(const Key('route-geometry-note'));
          final page = find
              .descendant(
                of: find.byType(ListView).first,
                matching: find.byType(Scrollable),
              )
              .first;
          await tester.scrollUntilVisible(note, 200, scrollable: page);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(note, findsOneWidget);
          expect(
            find.text('Part of the road path is unavailable.'),
            findsOneWidget,
          );
          expect(find.text('Road map'), findsOneWidget);
          expect(tester.getSize(note).width, lessThanOrEqualTo(size.width));
          expect(tester.getBottomLeft(note).dy, lessThanOrEqualTo(size.height));
        },
      );
    }
  });

  group('Geometry state, refresh and identity', () {
    final route = {
      'depot': {'latitude': 3.0, 'longitude': 101.0},
      'stops': [
        {'task_id': 'task-0', 'latitude': 3.01, 'longitude': 101.01},
      ],
    };
    List<Map<String, dynamic>> twoLegs(String status, {int base = 1}) => [
      leg(base, 'REMAINING', status, to: 'task-0'),
      leg(base + 1, 'RETURN', status, from: 'task-0'),
    ];
    Set<Polyline> lines = {};
    Widget host(Widget child) => MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: child)),
    );
    Widget map({
      Key? key,
      Object? geometryKey,
      required Future<RouteGeometry?> Function() loader,
      Map<String, dynamic>? routeData,
    }) => ProposedRouteMap(
      key: key,
      route: routeData ?? route,
      geometryKey: geometryKey,
      geometryLoader: loader,
      geometryMapBuilder: (_, p) {
        lines = p;
        return const SizedBox(height: 40);
      },
    );
    setUp(() => lines = {});

    testWidgets('rebuilds with a new loader closure keep the verified path', (
      tester,
    ) async {
      var reads = 0;
      Future<RouteGeometry?> load() async {
        reads++;
        return RouteGeometry.fromLegs(twoLegs('VERIFIED'));
      }

      await tester.pumpWidget(host(map(geometryKey: 'k1', loader: load)));
      await tester.pumpAndSettle();
      expect(lines, hasLength(2));
      // The page rebuilds every second (validity ticker) and its 30 s
      // freshness lapses; neither may drop or re-read the path.
      for (var i = 0; i < 3; i++) {
        await tester.pumpWidget(
          host(map(geometryKey: 'k1', loader: () => load())),
        );
        await tester.pump(const Duration(seconds: 31));
      }
      expect(reads, 1);
      expect(lines, hasLength(2));
      expect(find.byKey(const Key('route-geometry-note')), findsNothing);
      // A server re-read (new key) reads the path again.
      await tester.pumpWidget(host(map(geometryKey: 'k2', loader: load)));
      expect(lines, isEmpty, reason: 'cleared while re-authorizing');
      expect(find.text('Loading road path...'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(reads, 2);
      expect(lines, hasLength(2));
    });

    testWidgets('a late response from an older read is ignored', (
      tester,
    ) async {
      final slow = Completer<RouteGeometry?>();
      await tester.pumpWidget(
        host(map(geometryKey: 'old', loader: () => slow.future)),
      );
      await tester.pumpWidget(
        host(
          map(
            geometryKey: 'new',
            loader: () async =>
                RouteGeometry.fromLegs(twoLegs('VERIFIED', base: 7)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(lines.map((p) => p.polylineId.value).toSet(), {'leg-7', 'leg-8'});
      slow.complete(RouteGeometry.fromLegs(twoLegs('VERIFIED')));
      await tester.pumpAndSettle();
      expect(lines.map((p) => p.polylineId.value).toSet(), {'leg-7', 'leg-8'});
    });

    testWidgets('another route never shows the previous route\'s path', (
      tester,
    ) async {
      await tester.pumpWidget(
        host(
          map(
            key: const ValueKey('route-a'),
            loader: () async => RouteGeometry.fromLegs(twoLegs('VERIFIED')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(lines, hasLength(2));
      final pending = Completer<RouteGeometry?>();
      await tester.pumpWidget(
        host(map(key: const ValueKey('route-b'), loader: () => pending.future)),
      );
      expect(lines, isEmpty);
      expect(find.text('Loading road path...'), findsOneWidget);
      pending.complete(null);
      await tester.pumpAndSettle();
      expect(lines, isEmpty);
      expect(find.text('Road path unavailable.'), findsOneWidget);
    });

    testWidgets('a temporary failure offers Retry, not "unavailable"', (
      tester,
    ) async {
      var calls = 0;
      await tester.pumpWidget(
        host(
          map(
            loader: () async {
              if (++calls == 1) throw const FormatException('offline');
              return RouteGeometry.fromLegs(twoLegs('VERIFIED'));
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(lines, isEmpty);
      expect(find.text('Unable to load road path.'), findsOneWidget);
      expect(find.text('Road path unavailable.'), findsNothing);
      await tester.tap(find.byKey(const Key('route-geometry-retry')));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(lines, hasLength(2));
      expect(find.byKey(const Key('route-geometry-note')), findsNothing);
    });

    testWidgets('authorization revoked after a verified read clears the path', (
      tester,
    ) async {
      await tester.pumpWidget(
        host(
          map(
            geometryKey: 1,
            loader: () async => RouteGeometry.fromLegs(twoLegs('VERIFIED')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(lines, hasLength(2));
      // Lease expired / claim completed or released: the server now hides it.
      await tester.pumpWidget(
        host(
          map(
            geometryKey: 2,
            loader: () async => RouteGeometry.fromLegs(twoLegs('HIDDEN')),
          ),
        ),
      );
      expect(lines, isEmpty, reason: 'old path never shown while re-reading');
      await tester.pumpAndSettle();
      expect(lines, isEmpty);
      expect(find.text('Road path is hidden.'), findsOneWidget);
      expect(find.text('Unable to load road path.'), findsNothing);
    });

    testWidgets('no line leads to a pickup whose marker is hidden', (
      tester,
    ) async {
      // task-1's coordinates were redacted on the device (lease about to
      // expire) although the last server read still verified its legs.
      await tester.pumpWidget(
        host(
          map(
            routeData: {
              'depot': {'latitude': 3.0, 'longitude': 101.0},
              'stops': [
                {'task_id': 'task-0', 'latitude': 3.01, 'longitude': 101.01},
                {'task_id': 'task-1', 'latitude': null, 'longitude': null},
              ],
            },
            loader: () async => RouteGeometry.fromLegs([
              leg(1, 'REMAINING', 'VERIFIED', to: 'task-0'),
              leg(2, 'REMAINING', 'VERIFIED', from: 'task-0', to: 'task-1'),
              leg(3, 'RETURN', 'VERIFIED', from: 'task-1'),
            ]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(lines.map((p) => p.polylineId.value).toSet(), {'leg-1'});
      expect(find.text('Part of the road path is hidden.'), findsOneWidget);
    });
  });

  group('Map gestures and camera', () {
    test('the map claims drags, pinch and rotation inside it', () {
      final googleMap = buildRouteGoogleMap(
        markers: {
          const Marker(markerId: MarkerId('depot'), position: LatLng(3, 101)),
        },
        polylines: const {},
        onMapCreated: (_) {},
      );
      expect(googleMap.gestureRecognizers, hasLength(1));
      expect(
        googleMap.gestureRecognizers.single.constructor(),
        isA<EagerGestureRecognizer>(),
      );
      expect(googleMap.scrollGesturesEnabled, isTrue);
      expect(googleMap.zoomGesturesEnabled, isTrue);
      expect(googleMap.rotateGesturesEnabled, isTrue);
      expect(googleMap.zoomControlsEnabled, isTrue);
      expect(googleMap.myLocationEnabled, isFalse);
    });

    test('the camera fits once and never after the user moves the map', () {
      final fit = RouteCameraFit();
      expect(fit.shouldFit(withGeometry: false), isTrue); // markers on create
      expect(fit.shouldFit(withGeometry: true), isTrue); // first road path
      expect(fit.shouldFit(withGeometry: true), isFalse); // later re-reads
      expect(fit.shouldFit(withGeometry: false), isFalse);
      final moved = RouteCameraFit()..userInteracted();
      expect(moved.shouldFit(withGeometry: false), isFalse);
      expect(moved.shouldFit(withGeometry: true), isFalse);
    });
  });

  testWidgets('Proposed Route Details shows exactly one fallback message', (
    tester,
  ) async {
    const messages = [
      'Pickup and depot markers only.',
      'Road path unavailable. Showing depot and pickup markers only.',
      'Road path unavailable.',
      'Loading road path...',
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProposedRouteView(
              candidate: proposed.candidate(),
              fleet: const [],
              tasks: proposed.tasks(),
              geometryLoader: () async => {},
              geometryMapBuilder: (_, _) => const SizedBox(height: 40),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final button = find.byKey(const ValueKey('select-route-map-0'));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    final shown = [
      for (final m in messages)
        if (find.text(m).evaluate().isNotEmpty) m,
    ];
    expect(shown, ['Road path unavailable.']);
    expect(find.byKey(const Key('route-geometry-note')), findsOneWidget);
  });

  testWidgets('Proposed Route Details retries a failed geometry read', (
    tester,
  ) async {
    var calls = 0;
    Set<Polyline> lines = {};
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProposedRouteView(
              candidate: proposed.candidate(),
              fleet: const [],
              tasks: proposed.tasks(),
              geometryLoader: () async {
                if (++calls == 1) throw const FormatException('offline');
                return {
                  'v1': RouteGeometry.fromLegs([
                    leg(1, 'PLANNED', 'VERIFIED', to: 't1'),
                    leg(2, 'RETURN', 'VERIFIED', from: 't1'),
                  ]),
                };
              },
              geometryMapBuilder: (_, p) {
                lines = p;
                return const SizedBox(height: 40);
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final button = find.byKey(const ValueKey('select-route-map-0'));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.text('Unable to load road path.'), findsOneWidget);
    final retry = find.byKey(const Key('route-geometry-retry'));
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(lines, hasLength(2));
  });
}
