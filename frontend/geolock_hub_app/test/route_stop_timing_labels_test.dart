// Offline display tests for route-stop timing labels; no live Supabase calls.
// Labels only: planned and projected timestamps are shown exactly as stored.
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/route_display_formatters.dart';
import 'package:geolock_hub_app/routing/stop_timing_labels.dart';
import 'package:geolock_hub_app/ui/geolock_role_style.dart';

const a = (3.2201, 101.6201);
const b = (3.2302, 101.6302);
const c = (3.2403, 101.6403);

// Planned times from the live KLSEL example (route 714829dd), in UTC.
const t1 = '2026-12-03T08:03:40Z';
const t2 = '2026-12-03T08:14:44Z';
const t3 = '2026-12-03T08:24:44Z';
const sameAsStop2 = 'Same location as Stop 2 — the vehicle is already here.';

Map<String, dynamic> stop(
  int order,
  (double, double)? at,
  String planned, {
  Map<String, dynamic> extra = const {},
}) => {
  'task_id': 'task-$order',
  'claim_id': 'claim-$order',
  'stop_order': order,
  'title': 'Donation $order',
  'load_kg': 10,
  'task_status': 'PLANNED',
  'source_type': 'DIRECT_DONATION',
  'pickup_road_node_id': 'node-$order',
  if (at != null) ...{'pickup_latitude': at.$1, 'pickup_longitude': at.$2},
  'pickup_address': 'Jalan $order, Petaling Jaya',
  'actual_started_at': null,
  'planned_arrival': planned,
  'can_start': false,
  'can_complete': false,
  ...extra,
};

List<StopTimingLabel> labels(List<Map<String, dynamic>> stops) => [
  for (final s in stops) stopTimingLabel(s, stops),
];

Map<String, dynamic> routeData(
  List<Map<String, dynamic>> stops, {
  bool inProgress = false,
}) => {
  'contract': 'geolock.ngo-routing.v1',
  'ngo_id': 'synthetic-ngo',
  'route_id': 'synthetic-route',
  'snapshot_id': 'synthetic-snapshot',
  'candidate_id': 'synthetic-candidate',
  'vehicle_id': 'v1',
  'route_status': inProgress ? 'IN_PROGRESS' : 'AUTHORISED',
  'authorization_confirmed': true,
  'validation_status': 'ATTESTED',
  'vehicle_label': 'V1',
  'total_distance_km': 5.0,
  'total_duration_min': 35.0,
  'total_load_kg': 10.0 * stops.length,
  'pickup_count': stops.length,
  'pickup_location_count': stops.length,
  'departure_at': '2026-12-03T08:02:11Z',
  'actual_started_at': inProgress ? '2026-12-03T08:02:11Z' : null,
  'depot_road_node_id': 'depot-node',
  'depot': {'latitude': 3.21, 'longitude': 101.61},
  'can_close': false,
  'can_cancel': false,
  if (inProgress) ...{
    'dispatch_block_reason': 'PREVIOUS_PICKUP_UNRESOLVED',
    'next_executable_task_id': 'task-1',
  },
  'stops': stops,
};

List<Map<String, dynamic>> claimCards(Map<String, dynamic> data) {
  final now = DateTime.now().toUtc();
  return [
    for (final s in data['stops'] as List<Map<String, dynamic>>)
      {
        'claim_id': s['claim_id'],
        'listing_id': 'listing-${s['stop_order']}',
        'claim_status': 'ACTIVE',
        'lease_id': 'lease-${s['stop_order']}',
        'lease_status': 'ACTIVE',
        'lease_expires_at': now.add(const Duration(hours: 1)).toIso8601String(),
        'task_status': s['task_status'],
        'source_type': 'DIRECT_DONATION',
        'server_now': now.toIso8601String(),
        'lease_is_expired': false,
        'lease_recovery_pending': false,
      },
  ];
}

Future<void> openRoute(
  WidgetTester tester,
  Map<String, dynamic> data, {
  double width = 1200,
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = Size(width, 4000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final repo = NgoRoutingRepository(
    identity: () => 'synthetic-ngo',
    rpc: (name, params) async => switch (name) {
      'get_my_claim_cards_v2' => claimCards(data),
      'get_my_authorized_route' => data,
      'get_claimed_listing_detail' => {
        'claim_id': params['p_claim'],
        'listing_id': 'listing-detail',
        'source_type': 'DIRECT_DONATION',
      },
      _ => fail('Unexpected RPC: $name'),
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
        repository: repo,
        mapBuilder: (_) => const SizedBox(height: 40),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// The value shown under a fact label (the label and value share a Column).
Finder factValue(String label, String value) => find.descendant(
  of: find.ancestor(of: find.text(label), matching: find.byType(Column)).first,
  matching: find.text(value),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('stopTimingLabel', () {
    test('stops at different locations keep "Planned arrival"', () {
      for (final l in labels([
        stop(1, a, t1),
        stop(2, b, t2),
        stop(3, c, t3),
      ])) {
        expect(l.label, plannedArrivalLabel);
        expect(l.sameLocationNote, isNull);
      }
    });

    test('the second stop at one location is a scheduled pickup time', () {
      final l = labels([stop(1, a, t1), stop(2, b, t2), stop(3, b, t3)]);
      expect(l[0].label, plannedArrivalLabel);
      // The first stop at the shared location is the physical arrival.
      expect(l[1].label, plannedArrivalLabel);
      expect(l[1].sameLocationNote, isNull);
      expect(l[2].label, scheduledPickupTimeLabel);
      expect(l[2].sameLocationNote, sameAsStop2);
    });

    test('three or more consecutive stops name the earlier stops', () {
      final l = labels([
        stop(1, a, t1),
        for (var n = 2; n <= 5; n++) stop(n, b, t2),
      ]);
      expect(l[1].label, plannedArrivalLabel);
      expect(l[2].sameLocationNote, sameAsStop2);
      expect(
        l[3].sameLocationNote,
        'Same location as Stops 2 and 3 — the vehicle is already here.',
      );
      expect(
        l[4].sameLocationNote,
        'Same location as Stops 2–4 — the vehicle is already here.',
      );
      for (final later in l.skip(2)) {
        expect(later.label, scheduledPickupTimeLabel);
      }
    });

    test('nonconsecutive visits to one place are separate visits', () {
      for (final l in labels([
        stop(1, b, t1),
        stop(2, a, t2),
        stop(3, b, t3),
      ])) {
        expect(l.label, plannedArrivalLabel);
        expect(l.sameLocationNote, isNull);
      }
      // A gap in the stop numbers is not treated as consecutive either.
      for (final l in labels([stop(1, b, t1), stop(3, b, t3)])) {
        expect(l.label, plannedArrivalLabel);
      }
    });

    test('a run restarts after a different location', () {
      final l = labels([
        stop(1, b, t1),
        stop(2, b, t2),
        stop(3, a, t3),
        stop(4, b, t3),
        stop(5, b, t3),
      ]);
      expect(
        l[1].sameLocationNote,
        'Same location as Stop 1 — the vehicle is already here.',
      );
      expect(l[2].label, plannedArrivalLabel);
      expect(l[3].label, plannedArrivalLabel);
      expect(
        l[4].sameLocationNote,
        'Same location as Stop 4 — the vehicle is already here.',
      );
    });

    test('nearby, missing or withheld coordinates keep the plain label', () {
      final near = (b.$1 + 0.000001, b.$2);
      expect(
        labels([stop(1, b, t1), stop(2, near, t2)])[1].label,
        plannedArrivalLabel,
      );
      for (final l in labels([stop(1, null, t1), stop(2, null, t2)])) {
        expect(l.label, plannedArrivalLabel);
        expect(l.sameLocationNote, isNull);
      }
      expect(
        labels([
          stop(1, b, t1),
          stop(2, b, t2, extra: {'pickup_latitude': null}),
        ])[1].label,
        plannedArrivalLabel,
      );
    });

    test('a duplicate stop number keeps the plain label', () {
      final stops = [stop(1, b, t1), stop(2, b, t2), stop(2, b, t3)];
      for (final l in labels(stops)) {
        expect(l.label, plannedArrivalLabel);
      }
    });

    test('"start" is used only when the pickup window is known to be open', () {
      String labelWith(Object? opens) => labels([
        stop(1, a, t1),
        stop(2, b, t2),
        stop(3, b, t3, extra: {'pickup_window_start': opens}),
      ])[2].label;
      // The window opens after the planned time, so the vehicle waits.
      expect(labelWith('2026-12-03T08:40:00Z'), scheduledPickupTimeLabel);
      expect(labelWith('2026-12-03T08:00:00Z'), scheduledPickupStartLabel);
      expect(labelWith(t3), scheduledPickupStartLabel);
      // Unknown or unzoned windows are not evidence of the start time.
      expect(labelWith(null), scheduledPickupTimeLabel);
      expect(labelWith('2026-12-03T08:00:00'), scheduledPickupTimeLabel);
      expect(labelWith('not a time'), scheduledPickupTimeLabel);
    });

    test('a removed preceding stop is not described as a continuous visit', () {
      // The live case: Stop 2 removed (claim kept), Stop 3 at the same point.
      final l = labels([
        stop(1, a, t1),
        stop(2, b, t2, extra: {'detached': true}),
        stop(3, b, t3),
      ]);
      expect(l[2].label, scheduledPickupTimeLabel);
      expect(
        l[2].sameLocationNote,
        'Originally scheduled after Stop 2, which was removed from this route.',
      );
      expect(l[2].sameLocationNote, isNot(contains('already here')));
      // The removed stop itself gets no same-location note.
      expect(l[1].sameLocationNote, isNull);
    });

    test('several removed preceding stops are all named', () {
      final l = labels([
        stop(1, a, t1),
        stop(2, b, t2, extra: {'detached': true}),
        stop(3, b, t2, extra: {'detached': true}),
        stop(4, b, t3),
      ]);
      expect(
        l[3].sameLocationNote,
        'Originally scheduled after Stops 2 and 3, which were removed from this route.',
      );
    });

    test(
      'an intervening removed stop: only active stops are "already here"',
      () {
        final l = labels([
          stop(1, a, t1),
          stop(2, b, t2),
          stop(3, b, t2, extra: {'detached': true}),
          stop(4, b, t3),
          stop(5, b, t3),
        ]);
        expect(l[1].label, plannedArrivalLabel);
        expect(l[3].sameLocationNote, sameAsStop2);
        expect(
          l[4].sameLocationNote,
          'Same location as Stops 2 and 4 — the vehicle is already here.',
        );
        for (final later in [l[3], l[4]]) {
          expect(later.label, scheduledPickupTimeLabel);
        }
      },
    );

    test('active stops with a gap of removed ones are listed in full', () {
      final l = labels([
        stop(1, b, t1),
        stop(2, b, t1),
        stop(3, b, t2, extra: {'detached': true}),
        stop(4, b, t2),
        stop(5, b, t3),
      ]);
      expect(
        l[4].sameLocationNote,
        'Same location as Stops 1, 2 and 4 — the vehicle is already here.',
      );
    });

    test('deferred, resolved or reconciliation stops are not active', () {
      for (final extra in <Map<String, dynamic>>[
        {'deferred_status': 'RESOLVED_UNCOLLECTED'},
        {'deferred_status': 'DEFERRED'},
        {'deferred_for_reconciliation': true},
        {'needs_reconciliation': true},
        {'lease_expired_pending_recovery': true},
      ]) {
        final l = labels([
          stop(1, a, t1),
          stop(2, b, t2, extra: extra),
          stop(3, b, t3),
        ]);
        // No claim either way about whether the vehicle was at the location.
        expect(l[2].label, scheduledPickupTimeLabel, reason: '$extra');
        expect(l[2].sameLocationNote, isNull, reason: '$extra');
      }
    });

    test('collected and in-progress earlier stops are active', () {
      for (final status in ['COLLECTED', 'DISPATCHED']) {
        final l = labels([
          stop(1, a, t1),
          stop(2, b, t2, extra: {'task_status': status}),
          stop(3, b, t3),
        ]);
        expect(l[2].sameLocationNote, sameAsStop2, reason: status);
      }
    });

    test('consecutiveStopNumbers', () {
      expect(consecutiveStopNumbers([2, 3]), isTrue);
      expect(consecutiveStopNumbers([2, 3, 4, 5, 6]), isTrue);
      expect(consecutiveStopNumbers([1, 3]), isFalse);
      expect(consecutiveStopNumbers([2]), isFalse);
      expect(consecutiveStopNumbers([]), isFalse);
    });
  });

  group('Route Details', () {
    testWidgets('same-location stops: labels change, timestamps do not', (
      tester,
    ) async {
      await openRoute(
        tester,
        routeData([stop(1, a, t1), stop(2, b, t2), stop(3, b, t3)]),
      );
      expect(find.text('Planned arrival'), findsNWidgets(2));
      expect(find.text('Scheduled pickup time'), findsOneWidget);
      expect(find.text('Scheduled pickup start'), findsNothing);
      expect(
        factValue('Scheduled pickup time', routeMytTime(t3)),
        findsOneWidget,
      );
      expect(find.text(routeMytTime(t2)), findsOneWidget);
      expect(
        find.byKey(const Key('stop-same-location-task-3')),
        findsOneWidget,
      );
      expect(find.text(sameAsStop2), findsOneWidget);
      expect(find.byKey(const Key('stop-same-location-task-2')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('different-location stops are unchanged', (tester) async {
      await openRoute(
        tester,
        routeData([stop(1, a, t1), stop(2, b, t2), stop(3, c, t3)]),
      );
      expect(find.text('Planned arrival'), findsNWidgets(3));
      expect(find.text('Scheduled pickup time'), findsNothing);
      expect(find.text('Scheduled pickup start'), findsNothing);
      expect(find.textContaining('the vehicle is already here'), findsNothing);
      for (final t in [t1, t2, t3]) {
        expect(find.text(routeMytTime(t)), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('pickup-window waiting keeps "Scheduled pickup time"', (
      tester,
    ) async {
      await openRoute(
        tester,
        routeData([
          stop(1, a, t1),
          stop(2, b, t2),
          stop(
            3,
            b,
            t3,
            extra: {'pickup_window_start': '2026-12-03T08:40:00Z'},
          ),
        ]),
      );
      expect(find.text('Scheduled pickup time'), findsOneWidget);
      expect(find.text('Scheduled pickup start'), findsNothing);
      expect(find.text(sameAsStop2), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('an open pickup window allows "Scheduled pickup start"', (
      tester,
    ) async {
      await openRoute(
        tester,
        routeData([
          stop(1, a, t1),
          stop(2, b, t2),
          stop(
            3,
            b,
            t3,
            extra: {'pickup_window_start': '2026-12-03T08:00:00Z'},
          ),
        ]),
      );
      expect(find.text('Scheduled pickup start'), findsOneWidget);
      expect(find.text('Scheduled pickup time'), findsNothing);
      expect(
        factValue('Scheduled pickup start', routeMytTime(t3)),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('Expected pickup done keeps the projection visibility rules', (
      tester,
    ) async {
      const done = '2026-12-03T08:13:41Z';
      const deadline = '2026-12-03T12:38:25Z';
      await openRoute(
        tester,
        routeData(inProgress: true, [
          stop(
            1,
            a,
            t1,
            extra: {
              'projected_completion': done,
              'lease_deadline': deadline,
              'projected_feasible': false,
              'projection_reason': 'SERVICE_WINDOW',
            },
          ),
          // No live projection: nothing is shown for it.
          stop(
            2,
            b,
            t2,
            extra: {'projected_feasible': false, 'projection_reason': 'LEASE'},
          ),
          // Removed from the route: its projection stays hidden.
          stop(
            3,
            b,
            t3,
            extra: {
              'detached': true,
              'projected_completion': '2026-12-03T08:34:44Z',
              'lease_deadline': deadline,
            },
          ),
        ]),
      );
      expect(find.text('Expected pickup done'), findsOneWidget);
      expect(find.text('Projected finish'), findsNothing);
      expect(
        factValue('Expected pickup done', routeMytTime(done)),
        findsOneWidget,
      );
      expect(find.text('Claim deadline'), findsOneWidget);
      expect(find.byKey(const Key('stop-projection-task-1')), findsOneWidget);
      expect(find.byKey(const Key('stop-projection-task-2')), findsNothing);
      expect(find.byKey(const Key('stop-projection-task-3')), findsNothing);
      // SERVICE_WINDOW and LEASE warnings are still shown.
      expect(find.byKey(const Key('stop-infeasible-task-1')), findsOneWidget);
      expect(find.byKey(const Key('stop-infeasible-task-2')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'removed Stop 2: Stop 3 keeps its stored time and an accurate note',
      (tester) async {
        const done = '2026-12-03T08:46:00Z';
        const deadline = '2026-12-03T12:59:33Z';
        await openRoute(
          tester,
          routeData(inProgress: true, [
            stop(1, a, t1),
            stop(2, b, t2, extra: {'detached': true}),
            stop(
              3,
              b,
              t3,
              extra: {
                'projected_completion': done,
                'lease_deadline': deadline,
                'projected_feasible': true,
              },
            ),
          ]),
        );
        const note =
            'Originally scheduled after Stop 2, which was removed from this route.';
        expect(find.text(note), findsOneWidget);
        expect(find.textContaining('already here'), findsNothing);
        // The original schedule and the live projection are shown separately.
        expect(
          factValue('Scheduled pickup time', routeMytTime(t3)),
          findsOneWidget,
        );
        expect(
          factValue('Expected pickup done', routeMytTime(done)),
          findsOneWidget,
        );
        expect(
          factValue('Claim deadline', routeMytTime(deadline)),
          findsOneWidget,
        );
        expect(find.text('Removed from route'), findsOneWidget);
        expect(
          find.text(
            'This pickup was removed from the route. Its claim is still active and can be planned again.',
          ),
          findsOneWidget,
        );
        expect(find.byKey(const Key('detach-stop-task-2')), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('Remove from route follows backend can_detach only', (
      tester,
    ) async {
      await openRoute(
        tester,
        routeData(inProgress: true, [
          stop(1, a, t1),
          stop(
            2,
            b,
            t2,
            extra: {
              'can_detach': false,
              'projected_completion': '2026-12-03T08:24:44Z',
              'lease_deadline': '2026-12-03T12:59:27Z',
            },
          ),
          stop(
            3,
            b,
            t3,
            extra: {
              'can_detach': true,
              'projected_completion': '2026-12-03T08:34:44Z',
              'lease_deadline': '2026-12-03T12:59:33Z',
              'projected_feasible': false,
              'projection_reason': 'LEASE',
            },
          ),
        ]),
      );
      expect(find.byKey(const Key('detach-stop-task-3')), findsOneWidget);
      expect(find.byKey(const Key('detach-stop-task-2')), findsNothing);
      expect(find.byKey(const Key('detach-stop-task-1')), findsNothing);
      expect(find.byKey(const Key('stop-infeasible-task-3')), findsOneWidget);
      expect(find.text('Claim deadline'), findsNWidgets(2));
      expect(find.text(sameAsStop2), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    const longTitle =
        'Pre-Loved Clothes for the Community Shelter Winter Drive Collection';
    for (final width in [320.0, 360.0]) {
      for (final scale in [1.0, 1.3]) {
        testWidgets(
          '"Removed from route" badge is fully visible at ${width.toInt()} px, ${scale}x text',
          (tester) async {
            await openRoute(
              tester,
              routeData(inProgress: true, [
                stop(1, a, t1),
                stop(2, b, t2, extra: {'detached': true, 'title': longTitle}),
                stop(3, b, t3),
              ]),
              width: width,
              textScale: scale,
            );
            final label = find.text('Removed from route');
            await tester.scrollUntilVisible(label, 200);
            await tester.pumpAndSettle();
            expect(label, findsOneWidget);
            final paragraph = tester.renderObject<RenderParagraph>(label);
            expect(paragraph.didExceedMaxLines, isFalse);
            final chip = find.ancestor(of: label, matching: find.byType(Chip));
            final chipRect = tester.getRect(chip);
            final textRect = tester.getRect(label);
            // The whole label sits inside the badge and on screen.
            expect(textRect.left, greaterThanOrEqualTo(chipRect.left - 0.5));
            expect(textRect.right, lessThanOrEqualTo(chipRect.right + 0.5));
            expect(textRect.bottom, lessThanOrEqualTo(chipRect.bottom + 0.5));
            expect(chipRect.right, lessThanOrEqualTo(width));
            // Top-right, beside the (wrapping) title.
            final title = find.text('2. $longTitle');
            expect(title, findsOneWidget);
            final titleRect = tester.getRect(title);
            expect(chipRect.left, greaterThanOrEqualTo(titleRect.right));
            expect(chipRect.top, lessThanOrEqualTo(titleRect.top + 8));
            expect(chipRect.right, greaterThan(width * .75));
            // Neutral styling is unchanged.
            expect(
              tester.widget<Chip>(chip).labelStyle?.color,
              geoStatusTone('Removed from route'),
            );
            expect(
              find.text(
                'This pickup was removed from the route. Its claim is still active and can be planned again.',
              ),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox());
          },
        );
      }
    }
  });
}
