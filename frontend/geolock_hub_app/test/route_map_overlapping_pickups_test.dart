// Shared pickup locations on the route map: several stops at exactly the same
// coordinates become one pin ("2, 3") with a tap-to-list sheet. Synthetic data
// only: no platform map, Supabase project or routing worker.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:geolock_hub_app/routing/pickup_identity.dart';
import 'package:geolock_hub_app/routing/proposed_route_view.dart';
import 'package:geolock_hub_app/routing/route_geometry.dart';

const depot = LatLng(3.0, 101.0);
const alone = LatLng(3.1, 101.1);
const shared = LatLng(3.2, 101.2);

Map<String, dynamic> stop(
  int n, {
  LatLng? at,
  String? reference,
  Map<String, dynamic> extra = const {},
}) => {
  'task_id': 'task-$n',
  'claim_id': 'claim-$n',
  'donation_id': 'donation-$n',
  'vehicle_id': 'vehicle-1',
  'display_name': 'Donation $n',
  'display_address': 'Jalan $n, Petaling Jaya',
  if (at != null) ...{'latitude': at.latitude, 'longitude': at.longitude},
  if (reference != null) ...{
    'pickup_reference': reference,
    'pickup_reference_label': 'Donation ref.',
  },
  ...extra,
};

Map<String, dynamic> route(List<Map<String, dynamic>> stops) => {
  'depot': {'latitude': depot.latitude, 'longitude': depot.longitude},
  'stops': stops,
};

Map<String, Marker> byId(Set<Marker> markers) => {
  for (final m in markers) m.markerId.value: m,
};

void main() {
  group('grouping', () {
    test('two stops at identical coordinates share one "2, 3" pin', () {
      final markers = byId(
        proposedMarkers(
          route([stop(1, at: alone), stop(2, at: shared), stop(3, at: shared)]),
          const {},
        ),
      );
      expect(markers.keys, {'depot', 'pickup-1', 'pickup-2-3'});
      expect(markers['pickup-2-3']!.position, shared);
      expect(
        markers['pickup-2-3']!.infoWindow.title,
        'Stops 2 and 3 · same location',
      );
      // A single stop is unchanged.
      expect(markers['pickup-1']!.infoWindow.title, '1. Donation 1');
      expect(markers['pickup-1']!.onTap, isNull);
    });

    test('three and five stops: compact labels, complete ordered numbers', () {
      final three = pickupPinGroups(
        route([for (var n = 1; n <= 3; n++) stop(n, at: shared)]),
      );
      expect(three.single.label, '1, 2, 3');
      expect(three.single.markerId, 'pickup-1-2-3');
      final five = pickupPinGroups(
        route([
          stop(1, at: alone),
          for (var n = 2; n <= 6; n++) stop(n, at: shared),
        ]),
      );
      expect(five.map((g) => g.label), ['1', '2, 3 +3']);
      expect(five.last.numbers, [2, 3, 4, 5, 6]);
      expect(five.last.stops.map((s) => s['task_id']), [
        'task-2',
        'task-3',
        'task-4',
        'task-5',
        'task-6',
      ]);
    });

    test('distinct nearby coordinates are never merged (exact match only)', () {
      const nearby = LatLng(3.2000001, 101.2); // about 1 cm away
      final groups = pickupPinGroups(
        route([stop(1, at: shared), stop(2, at: nearby)]),
      );
      expect(groups.map((g) => g.markerId), ['pickup-1', 'pickup-2']);
      expect(groups.map((g) => g.position), [shared, nearby]);
    });

    test('non-adjacent stops at one location group in route order', () {
      final groups = pickupPinGroups(
        route([stop(1, at: shared), stop(2, at: alone), stop(3, at: shared)]),
      );
      expect(groups.map((g) => g.label), ['1, 3', '2']);
    });

    test('a withheld stop is excluded from the label, count and list', () {
      // Stop 3 is at the same place, but its location is withheld (no coordinates).
      final groups = pickupPinGroups(
        route([
          stop(1, at: alone),
          stop(2, at: shared),
          stop(3),
          stop(4, at: shared),
        ]),
      );
      final sharedGroup = groups.singleWhere((g) => g.shared);
      expect(sharedGroup.label, '2, 4');
      expect(sharedGroup.numbers, [2, 4]);
      expect(sharedGroup.stops.map((s) => s['task_id']), ['task-2', 'task-4']);
      expect(
        proposedMarkers(
          route([stop(2, at: shared), stop(3)]),
          const {},
        ).map((m) => m.markerId.value).toSet(),
        {'depot', 'pickup-1'},
      );
    });

    test(
      'routing data is only read: stops, order, IDs and coordinates unchanged',
      () {
        final data = route([
          stop(1, at: alone),
          stop(2, at: shared, extra: {'requires_handover': true}),
          stop(3, at: shared),
        ]);
        final before = jsonEncode(data);
        final markers = byId(
          proposedMarkers(data, const {}, onSharedPinTap: (_) {}),
        );
        pickupPinGroups(data);
        expect(jsonEncode(data), before);
        expect(markers['pickup-2-3']!.position.latitude, shared.latitude);
        expect(markers['pickup-2-3']!.position.longitude, shared.longitude);
      },
    );
  });

  group('ProposedRouteMap', () {
    Future<Set<Marker>> pump(
      WidgetTester tester,
      Map<String, dynamic> data, {
      RouteGeometry? geometry,
    }) async {
      var markers = <Marker>{};
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProposedRouteMap(
                route: data,
                geometryLoader: () async => geometry,
                geometryMapBuilder: (m, _) {
                  markers = m;
                  return const SizedBox(height: 40);
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return markers;
    }

    testWidgets(
      'tapping a shared pin lists each stop separately, with no actions',
      (tester) async {
        final data = route([
          stop(1, at: alone, reference: 'DN-111'),
          stop(2, at: shared, reference: 'DN-222'),
          stop(
            3,
            at: shared,
            extra: {
              'source_type': 'DIRECT_DONATION',
              'donation_id': '00000000-0000-4000-8000-000000000333',
            },
          ),
        ]);
        final markers = byId(await pump(tester, data));
        expect(markers.keys, containsAll(['pickup-1', 'pickup-2-3']));
        expect(find.byKey(const Key('shared-pickup-sheet')), findsNothing);
        markers['pickup-2-3']!.onTap!();
        await tester.pumpAndSettle();
        final sheet = find.byKey(const Key('shared-pickup-sheet'));
        expect(sheet, findsOneWidget);
        expect(find.text('2 stops at this location'), findsOneWidget);
        expect(
          find.text('Pickups at this location are handled one after another.'),
          findsOneWidget,
        );
        expect(find.text('Stop 2 · Donation 2'), findsOneWidget);
        expect(find.text('Stop 3 · Donation 3'), findsOneWidget);
        expect(find.text('Stop 1 · Donation 1'), findsNothing);
        expect(find.textContaining('Jalan 2'), findsOneWidget);
        expect(find.text('Donation ref. DN-222'), findsOneWidget);
        final derived = pickupReference(
          data['stops'][2] as Map<String, dynamic>,
        );
        if (derived != null) {
          expect(find.text('Donation ref. $derived'), findsOneWidget);
        }
        // Read-only: no collection, completion or other action inside the sheet.
        for (final type in [
          FilledButton,
          ElevatedButton,
          TextButton,
          OutlinedButton,
          IconButton,
        ]) {
          expect(
            find.descendant(of: sheet, matching: find.byType(type)),
            findsNothing,
          );
        }
        expect(
          tester.getTopLeft(find.byKey(const Key('shared-pickup-stop-2'))).dy,
          lessThan(
            tester.getTopLeft(find.byKey(const Key('shared-pickup-stop-3'))).dy,
          ),
        );
      },
    );

    testWidgets('a large group shows "2, 3 +3" and lists all five stops', (
      tester,
    ) async {
      final data = route([
        stop(1, at: alone),
        for (var n = 2; n <= 6; n++) stop(n, at: shared),
      ]);
      final markers = byId(await pump(tester, data));
      expect(markers.keys, containsAll(['pickup-1', 'pickup-2-3-4-5-6']));
      markers['pickup-2-3-4-5-6']!.onTap!();
      await tester.pumpAndSettle();
      expect(find.text('5 stops at this location'), findsOneWidget);
      for (var n = 2; n <= 6; n++) {
        expect(find.byKey(Key('shared-pickup-stop-$n')), findsOneWidget);
      }
    });

    testWidgets('a withheld stop never appears in the sheet', (tester) async {
      final data = route([stop(1, at: shared), stop(2), stop(3, at: shared)]);
      final markers = byId(await pump(tester, data));
      expect(markers.keys, containsAll(['pickup-1-3']));
      markers['pickup-1-3']!.onTap!();
      await tester.pumpAndSettle();
      expect(find.text('2 stops at this location'), findsOneWidget);
      // Stops 1 and 3 are separate visits, not one continuous stay.
      expect(find.byKey(const Key('shared-pickup-sequence')), findsNothing);
      expect(find.byKey(const Key('shared-pickup-stop-2')), findsNothing);
      expect(find.textContaining('Donation 2'), findsNothing);
      expect(find.textContaining('Jalan 2'), findsNothing);
    });

    testWidgets('road access ring, driving route and legend are preserved', (
      tester,
    ) async {
      const roadNode = LatLng(3.201, 101.2);
      final geometry = RouteGeometry.fromLegs([
        {
          'seq': 1,
          'kind': 'PLANNED',
          'status': 'VERIFIED',
          'to_task_id': 'task-1',
          'points': [
            [depot.latitude, depot.longitude],
            [roadNode.latitude, roadNode.longitude],
          ],
        },
        {
          'seq': 2,
          'kind': 'PLANNED',
          'status': 'SAME_LOCATION',
          'from_task_id': 'task-1',
          'to_task_id': 'task-2',
        },
        {
          'seq': 3,
          'kind': 'RETURN',
          'status': 'VERIFIED',
          'from_task_id': 'task-2',
          'points': [
            [roadNode.latitude, roadNode.longitude],
            [depot.latitude, depot.longitude],
          ],
        },
      ]);
      final markers = byId(
        await pump(
          tester,
          route([stop(1, at: shared), stop(2, at: shared)]),
          geometry: geometry,
        ),
      );
      expect(markers.keys, {'depot', 'pickup-1-2', 'road-access-1'});
      expect(
        markers['road-access-1']!.infoWindow.title,
        'Road access for stops 1 and 2',
      );
      expect(find.text('Pickup location'), findsOneWidget);
      expect(find.text('Road access'), findsOneWidget);
      expect(find.text('Driving route'), findsOneWidget);
      expect(find.text('Same location (e.g. 2, 3)'), findsOneWidget);
    });

    testWidgets('without shared locations the legend is unchanged', (
      tester,
    ) async {
      await pump(tester, route([stop(1, at: alone), stop(2, at: shared)]));
      expect(find.text('Pickup location'), findsOneWidget);
      expect(find.text('Same location (e.g. 2, 3)'), findsNothing);
    });
  });
}
