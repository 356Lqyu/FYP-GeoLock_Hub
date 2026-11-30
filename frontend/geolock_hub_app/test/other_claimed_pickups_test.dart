// Synthetic protected-read responses only; no Supabase connection or writes.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/ui/myt_timestamp.dart';
import 'package:geolock_hub_app/ui/pickup_type_badge.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/other_claimed_pickups.dart';

const _now = '2026-11-28T19:37:00Z'; // 03:37 MYT
const _v3 = 'HUB_OPERATING_HOURS_DIRECT_0900_1800';
const _v4 = 'HUB_OPERATING_HOURS_DIRECT_0900_2100';

Map<String, dynamic> card(
  String id, {
  String title = 'Household rice',
  String source = 'DIRECT_DONATION',
  String task = 'CONFIRMED',
  bool expired = false,
}) => {
  'claim_id': id,
  'listing_id': 'listing-$id',
  'claim_status': 'ACTIVE',
  'lease_id': 'lease-$id',
  'lease_status': 'ACTIVE',
  'lease_expires_at': expired ? '2026-11-28T19:00:00Z' : '2026-11-29T01:37:00Z',
  'task_status': task,
  'source_type': source,
  'listing_weight_kg': 12,
  'title': title,
  'server_now': _now,
  'lease_is_expired': expired,
  'lease_recovery_pending': expired,
};

Map<String, dynamic> task(String claim, String title) => {
  'task_id': 'task-$claim',
  'claim_id': claim,
  'title': title,
  'load_kg': 12,
  'task_status': 'CONFIRMED',
  'source_type': 'DIRECT_DONATION',
};

Map<String, dynamic> overview(List<Map<String, dynamic>> eligible) => {
  'contract': 'geolock.ngo-routing.v1',
  'ngo_id': 'ngo',
  'policy_id': 'policy',
  'pickup_time_rule': _v4,
  'authorization_enforced': true,
  'eligible_tasks': eligible,
  'routes': [],
};

class Backend {
  Backend({this.eligible = const [], this.cards = const []});
  List<Map<String, dynamic>> eligible;
  List<Map<String, dynamic>> cards;
  bool failOverview = false, failCards = false;
  int overviewReads = 0, cardReads = 0;

  late final repo = NgoRoutingRepository(
    identity: () => 'ngo',
    rpc: (name, _) async {
      switch (name) {
        case 'list_my_vehicles':
          return {
            'fleet_outcome': 'AVAILABLE_VEHICLES',
            'vehicles': [
              {
                'vehicle_id': 'van',
                'ngo_user_id': 'ngo',
                'vehicle_label': 'Van',
                'payload_capacity_kg': 100,
                'active_flag': true,
                'available_for_planning': true,
                'eligible_for_planning': true,
              },
            ],
          };
        case 'get_my_routing_overview':
          overviewReads++;
          if (failOverview) throw StateError('overview unavailable');
          return overview(eligible);
        case 'get_my_claim_cards_v2':
          cardReads++;
          if (failCards) throw StateError('claim cards unavailable');
          return cards;
        default:
          throw StateError('Unexpected RPC: $name');
      }
    },
    planner: (_) async => throw StateError('No planning in these tests'),
  );
}

Future<void> open(WidgetTester tester, Backend backend) async {
  tester.view.physicalSize = const Size(1200, 3200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(home: NgoRoutesPage(repository: backend.repo)),
  );
  await tester.pumpAndSettle();
}

Future<void> selectVan(WidgetTester tester) async {
  await tester.tap(find.byType(CheckboxListTile));
  await tester.pumpAndSettle();
}

VoidCallback? generate(WidgetTester tester) => tester
    .widget<FilledButton>(find.byKey(const Key('generate-route')))
    .onPressed;

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('otherClaimedPickups (display classification only)', () {
    test('keeps active CONFIRMED claims that are not eligible', () {
      final result = otherClaimedPickups(
        overview: overview([task('c0', 'Rice')]),
        claims: [card('c0'), card('c1')],
        routeDetails: const [],
      );
      expect(result.map((c) => c.claimId), ['c1']);
    });

    test('drops expired, route-assigned and malformed claims', () {
      final result = otherClaimedPickups(
        overview: overview([]),
        claims: [
          card('expired', expired: true),
          card('planned', task: 'PLANNED'),
          card('dispatched', task: 'DISPATCHED'),
          card('collected', task: 'COLLECTED'),
          {'claim_id': 'partial', 'task_status': 'CONFIRMED'},
          card('routed'),
          card('detached'),
        ],
        routeDetails: [
          {
            'stops': [
              {'claim_id': 'routed'},
              {'claim_id': 'detached', 'detached': true},
            ],
          },
        ],
      );
      expect(result.map((c) => c.claimId), ['detached']);
    });

    test('lists nothing while eligibility is unknown', () {
      expect(
        otherClaimedPickups(
          overview: null,
          claims: [card('c1')],
          routeDetails: const [],
        ),
        isEmpty,
      );
    });

    test('pickup hours use the claim source type', () {
      final [household, hub] = otherClaimedPickups(
        overview: overview([]),
        claims: [
          card('h'),
          card('b', source: 'HUB_BATCH'),
        ],
        routeDetails: const [],
      );
      expect(otherClaimedPickupHours(household, _v3), '09:00–18:00 MYT');
      expect(otherClaimedPickupHours(household, _v4), '09:00–21:00 MYT');
      expect(
        otherClaimedPickupHours(household, null),
        'Check pickup availability',
      );
      expect(otherClaimedPickupHours(hub, _v3), 'Hub operating hours');
      expect(otherClaimedPickupHours(hub, _v4), 'Hub operating hours');
    });
  });

  testWidgets('eligible tasks only: no other section, Generate enabled', (
    tester,
  ) async {
    final backend = Backend(
      eligible: [task('c0', 'Rice')],
      cards: [card('c0', title: 'Rice')],
    );
    await open(tester, backend);
    expect(find.text('Eligible claimed pickup tasks'), findsOneWidget);
    expect(find.text('Rice'), findsOneWidget);
    expect(
      find.widgetWithText(PickupTypeBadge, 'Direct Pickup'),
      findsOneWidget,
    );
    expect(find.text('Not currently plannable'), findsNothing);
    await selectVan(tester);
    expect(generate(tester), isNotNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'temporarily ineligible claim is shown, not selectable, Generate disabled',
    (tester) async {
      final backend = Backend(cards: [card('c1')]);
      await open(tester, backend);
      expect(find.text('Not currently plannable'), findsOneWidget);
      final pickup = find.byKey(const Key('other-claim-c1'));
      expect(pickup, findsOneWidget);
      Finder field(String value) =>
          find.descendant(of: pickup, matching: find.text(value));
      for (final value in [
        'Household rice',
        '12 kg',
        'Household pickup',
        'Active',
        'Confirmed',
        'Lease expires',
        mytTimestamp('2026-11-29T01:37:00Z')!,
        'Pickup hours',
        '09:00–21:00 MYT',
      ]) {
        expect(field(value), findsOneWidget);
      }
      // The only checkbox is the vehicle; pickups are never individually selectable.
      expect(find.byType(CheckboxListTile), findsOneWidget);
      await selectVan(tester);
      expect(generate(tester), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('mixed eligibility keeps normal Generate Route behaviour', (
    tester,
  ) async {
    final backend = Backend(
      eligible: [task('c0', 'Rice')],
      cards: [
        card('c0', title: 'Rice'),
        card('c1', title: 'Community Hub Batch', source: 'HUB_BATCH'),
      ],
    );
    await open(tester, backend);
    expect(find.text('Rice'), findsOneWidget);
    expect(find.text('Community Hub Batch'), findsOneWidget);
    expect(find.byKey(const Key('other-claim-c0')), findsNothing);
    expect(find.byKey(const Key('other-claim-c1')), findsOneWidget);
    expect(find.text('Hub operating hours'), findsOneWidget);
    await selectVan(tester);
    expect(generate(tester), isNotNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('successful empty read shows the new-route empty state', (
    tester,
  ) async {
    await open(tester, Backend());
    expect(
      find.text(
        'No pickups available for a new route. Check your existing routes below.',
      ),
      findsOneWidget,
    );
    expect(find.text('Not currently plannable'), findsNothing);
    await selectVan(tester);
    expect(generate(tester), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('expired leases are listed in neither section', (tester) async {
    final backend = Backend(
      eligible: [task('c0', 'Eligible but expired')],
      cards: [
        card('c0', title: 'Eligible but expired', expired: true),
        card('c1', title: 'Other expired', expired: true),
      ],
    );
    await open(tester, backend);
    expect(find.text('Eligible but expired'), findsNothing);
    expect(find.text('Other expired'), findsNothing);
    expect(find.text('Not currently plannable'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('route-assigned or dispatched claims are never new pickups', (
    tester,
  ) async {
    final backend = Backend(
      cards: [
        card('p', title: 'Planned pickup', task: 'PLANNED'),
        card('d', title: 'Dispatched pickup', task: 'DISPATCHED'),
      ],
    );
    await open(tester, backend);
    expect(find.text('Planned pickup'), findsNothing);
    expect(find.text('Dispatched pickup'), findsNothing);
    expect(find.text('Not currently plannable'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('claim-card failure keeps eligible tasks and says so', (
    tester,
  ) async {
    final backend = Backend(eligible: [task('c0', 'Rice')])..failCards = true;
    await open(tester, backend);
    expect(find.text('Rice'), findsOneWidget);
    expect(find.byKey(const Key('other-claims-unavailable')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('overview failure lists no claim as eligible or other', (
    tester,
  ) async {
    final backend = Backend(cards: [card('c1')])..failOverview = true;
    await open(tester, backend);
    expect(find.text('Unable to load pickup routes.'), findsOneWidget);
    expect(find.text('Household rice'), findsNothing);
    expect(find.textContaining('No pickups available'), findsNothing);
    expect(find.text('Not currently plannable'), findsNothing);
    expect(generate(tester), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('manual refresh re-reads eligibility and claim details', (
    tester,
  ) async {
    final backend = Backend(cards: [card('c1')]);
    await open(tester, backend);
    expect(backend.overviewReads, 1);
    expect(backend.cardReads, 1);
    expect(find.byKey(const Key('other-claim-c1')), findsOneWidget);
    // The pickup becomes eligible later (for example inside pickup hours).
    backend.eligible = [task('c1', 'Household rice')];
    await tester.tap(find.byTooltip('Refresh routes'));
    await tester.pumpAndSettle();
    expect(backend.overviewReads, 2);
    expect(backend.cardReads, 2);
    expect(find.byKey(const Key('other-claim-c1')), findsNothing);
    expect(find.text('Household rice'), findsOneWidget);
    expect(find.text('Not currently plannable'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
