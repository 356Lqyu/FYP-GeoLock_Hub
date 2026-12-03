// Route map presentation: pickup location vs road access vs driving route.
// Synthetic geometry only: no platform map, Supabase project or worker.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:geolock_hub_app/routing/proposed_route_view.dart';
import 'package:geolock_hub_app/routing/route_geometry.dart';

const depot = LatLng(3.0, 101.0);
const pickup1 = LatLng(3.1, 101.1);
const pickup2 = LatLng(3.2, 101.2);
const access1 = LatLng(3.101, 101.1); // about 110 m from pickup 1
const access2 = LatLng(3.201, 101.2);

Map<String, dynamic> leg(
  int seq,
  String kind,
  String status, {
  String? from,
  String? to,
  List<LatLng> points = const [],
}) => {
  'seq': seq,
  'kind': kind,
  'status': status,
  'from_task_id': from,
  'to_task_id': to,
  if (status == 'VERIFIED')
    'points': [
      for (final p in points) [p.latitude, p.longitude],
    ],
};

Map<String, dynamic> route({bool hideSecond = false}) => {
  'depot': {'latitude': depot.latitude, 'longitude': depot.longitude},
  'stops': [
    {
      'task_id': 'task-1',
      'latitude': pickup1.latitude,
      'longitude': pickup1.longitude,
    },
    if (hideSecond)
      {'task_id': 'task-2'} // location withheld: no coordinates
    else
      {
        'task_id': 'task-2',
        'latitude': pickup2.latitude,
        'longitude': pickup2.longitude,
      },
  ],
};

/// Depot -> 1 -> 2 -> depot, every leg verified, ending at road nodes.
List<Map<String, dynamic>> verifiedLegs({
  LatLng a1 = access1,
  LatLng a2 = access2,
  String second = 'VERIFIED',
  String returnStatus = 'VERIFIED',
}) => [
  leg(
    1,
    'PLANNED',
    'VERIFIED',
    to: 'task-1',
    points: [depot, const LatLng(3.05, 101.05), a1],
  ),
  leg(
    2,
    'PLANNED',
    second,
    from: 'task-1',
    to: 'task-2',
    points: [a1, const LatLng(3.15, 101.15), a2],
  ),
  leg(
    3,
    'RETURN',
    returnStatus,
    from: 'task-2',
    points: [a2, const LatLng(3.1, 101.05), depot],
  ),
];

void main() {
  group('road access points', () {
    test('come only from drawable legs, at the stop end of each leg', () {
      final points = roadAccessPoints(RouteGeometry.fromLegs(verifiedLegs()));
      expect(points, {'task-1': access1, 'task-2': access2});
    });

    test('a hidden or unavailable leg never yields an invented point', () {
      // Only the legs touching task-2 are not drawable.
      final points = roadAccessPoints(
        RouteGeometry.fromLegs(
          verifiedLegs(second: 'HIDDEN', returnStatus: 'UNAVAILABLE'),
        ),
      );
      expect(points, {'task-1': access1});
      expect(roadAccessPoints(null), isEmpty);
      expect(roadAccessPoints(RouteGeometry.fromLegs(const [])), isEmpty);
    });

    test('the outbound leg is used when the inbound one is not drawn', () {
      final points = roadAccessPoints(
        RouteGeometry.fromLegs([
          leg(1, 'TRAVELLED', 'UNAVAILABLE', to: 'task-1'),
          leg(
            2,
            'REMAINING',
            'VERIFIED',
            from: 'task-1',
            to: 'task-2',
            points: [access1, access2],
          ),
        ]),
      );
      expect(points, {'task-1': access1, 'task-2': access2});
    });

    test('stop labels are plain language', () {
      expect(stopNumbersLabel([2]), 'stop 2');
      expect(stopNumbersLabel([2, 3]), 'stops 2 and 3');
      expect(stopNumbersLabel([1, 2, 3]), 'stops 1, 2 and 3');
    });
  });

  group('road access markers', () {
    Set<Marker> markersFor(
      Map<String, dynamic> r,
      List<Map<String, dynamic>> legs,
    ) {
      final shown = {
        for (final stop in (r['stops'] as List).cast<Map<String, dynamic>>())
          if (routingPoint(stop) != null) stop['task_id'],
      };
      return roadAccessMarkers(
        r,
        RouteGeometry.fromLegs(legs).limitedTo(shown),
        const {},
      );
    }

    test(
      'one marker per pickup at the verified road endpoint, never at the pin',
      () {
        final markers = {
          for (final m in markersFor(route(), verifiedLegs()))
            m.markerId.value: m,
        };
        expect(markers.keys, {'road-access-1', 'road-access-2'});
        expect(markers['road-access-1']!.position, access1);
        expect(markers['road-access-2']!.position, access2);
        expect(
          markers['road-access-1']!.infoWindow.title,
          'Road access for stop 1',
        );
        expect(
          markers['road-access-1']!.infoWindow.snippet,
          contains('numbered pin shows the pickup location'),
        );
      },
    );

    test('a withheld pickup gets no road access marker and no road line', () {
      final r = route(hideSecond: true);
      final markers = markersFor(r, verifiedLegs());
      expect(markers.map((m) => m.markerId.value), ['road-access-1']);
    });

    test('a shared road node shows one marker naming both stops', () {
      final markers = markersFor(route(), verifiedLegs(a2: access1));
      expect(markers, hasLength(1));
      expect(markers.single.markerId.value, 'road-access-1');
      expect(markers.single.infoWindow.title, 'Road access for stops 1 and 2');
    });

    test('a road point on top of a pin is not drawn twice', () {
      // Stop 1 sits on its road node; stop 2's road node is stop 1's pin.
      final markers = markersFor(
        route(),
        verifiedLegs(a1: pickup1, a2: const LatLng(3.100001, 101.1)),
      );
      expect(markers, isEmpty);
      // Within 3 m of the depot as well.
      expect(markersFor(route(), verifiedLegs(a1: depot, a2: depot)), isEmpty);
    });

    test('metresBetween is a plain great-circle distance', () {
      expect(metresBetween(pickup1, access1), closeTo(111.2, 0.5));
      expect(metresBetween(pickup1, pickup1), 0);
    });
  });

  group('ProposedRouteMap', () {
    Future<(Set<Marker>, Set<Polyline>)> pump(
      WidgetTester tester,
      Map<String, dynamic> r,
      RouteGeometry? geometry,
    ) async {
      var markers = <Marker>{};
      var lines = <Polyline>{};
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProposedRouteMap(
                route: r,
                geometryLoader: () async => geometry,
                geometryMapBuilder: (m, p) {
                  markers = m;
                  lines = p;
                  return const SizedBox(height: 40);
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return (markers, lines);
    }

    testWidgets(
      'pickup pins stay at the donor location, road access is separate',
      (tester) async {
        final (markers, lines) = await pump(
          tester,
          route(),
          RouteGeometry.fromLegs(verifiedLegs()),
        );
        final byId = {for (final m in markers) m.markerId.value: m};
        expect(byId.keys, {
          'depot',
          'pickup-1',
          'pickup-2',
          'road-access-1',
          'road-access-2',
        });
        expect(byId['pickup-1']!.position, pickup1);
        expect(byId['pickup-2']!.position, pickup2);
        // Only the verified legs are drawn; no line ever reaches a pickup pin.
        expect(lines.map((p) => p.polylineId.value).toSet(), {
          'leg-1',
          'leg-2',
          'leg-3',
        });
        for (final line in lines) {
          expect(line.points, isNot(contains(pickup1)));
          expect(line.points, isNot(contains(pickup2)));
        }
        expect(find.byKey(const Key('route-map-legend')), findsOneWidget);
        expect(find.text('Pickup location'), findsOneWidget);
        expect(find.text('Road access'), findsOneWidget);
        expect(find.text('Driving route'), findsOneWidget);
      },
    );

    testWidgets(
      'no verified path: pins only, legend shows only Pickup location',
      (tester) async {
        final (markers, lines) = await pump(
          tester,
          route(),
          RouteGeometry.fromLegs([
            leg(1, 'PLANNED', 'UNAVAILABLE', to: 'task-1'),
            leg(2, 'PLANNED', 'HIDDEN', from: 'task-1', to: 'task-2'),
            leg(3, 'RETURN', 'UNAVAILABLE', from: 'task-2'),
          ]),
        );
        expect(markers.map((m) => m.markerId.value).toSet(), {
          'depot',
          'pickup-1',
          'pickup-2',
        });
        expect(lines, isEmpty);
        expect(find.text('Pickup location'), findsOneWidget);
        expect(find.text('Road access'), findsNothing);
        expect(find.text('Driving route'), findsNothing);
        // The existing hidden/unavailable note is unchanged.
        expect(find.text('Part of the road path is hidden.'), findsNothing);
        expect(find.text('Road path is hidden.'), findsOneWidget);
      },
    );

    testWidgets(
      'a hidden leg keeps the existing note and invents no road access',
      (tester) async {
        final (markers, lines) = await pump(
          tester,
          route(),
          RouteGeometry.fromLegs(
            verifiedLegs(second: 'HIDDEN', returnStatus: 'HIDDEN'),
          ),
        );
        expect(markers.map((m) => m.markerId.value).toSet(), {
          'depot',
          'pickup-1',
          'pickup-2',
          'road-access-1',
        });
        expect(lines.map((p) => p.polylineId.value).toSet(), {'leg-1'});
        expect(find.text('Part of the road path is hidden.'), findsOneWidget);
      },
    );

    testWidgets('a withheld pickup has no pin, no road access and no line', (
      tester,
    ) async {
      final (markers, lines) = await pump(
        tester,
        route(hideSecond: true),
        RouteGeometry.fromLegs(verifiedLegs()),
      );
      expect(markers.map((m) => m.markerId.value).toSet(), {
        'depot',
        'pickup-1',
        'road-access-1',
      });
      expect(lines.map((p) => p.polylineId.value).toSet(), {'leg-1'});
    });
  });
}
