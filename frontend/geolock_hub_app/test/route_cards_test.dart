// Synthetic protected-read responses only; no DEV connection or writes.
import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/ui/myt_timestamp.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/routing/route_card_view.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/ui/geolock_role_style.dart';
import 'route_details_presentation_test.dart' as sample;

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('route empty state requires a fresh successful read', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final firstRead = Completer<Object?>();
    final overview = {
      'contract': 'geolock.ngo-routing.v1',
      'ngo_id': 'synthetic-ngo',
      'eligible_tasks': [],
      'routes': [],
      'policy_id': 'policy',
      'authorization_enforced': true,
    };
    var reads = 0;
    var failFleet = false;
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      planner: (_) async => fail('No planning expected'),
      rpc: (name, _) async => switch (name) {
        'get_my_routing_overview' => switch (++reads) {
          1 => await firstRead.future,
          2 => throw StateError('Route list unavailable'),
          _ => overview,
        },
        'list_my_vehicles' =>
          failFleet
              ? throw StateError('Vehicles unavailable')
              : {'vehicles': []},
        'get_my_claim_cards_v2' => [],
        _ => fail('Unexpected RPC: $name'),
      },
    );
    await tester.pumpWidget(MaterialApp(home: NgoRoutesPage(repository: repo)));
    final empty = find.text('No pickup routes yet.');
    expect(find.byKey(const Key('route-setup-loading')), findsOneWidget);
    expect(empty, findsNothing);

    firstRead.complete(overview);
    await tester.pumpAndSettle();
    expect(empty, findsOneWidget);
    expect(
      tester.getTopLeft(empty).dy,
      greaterThan(tester.getBottomLeft(find.text('Your pickup routes')).dy),
    );

    await tester.pump(const Duration(seconds: 31));
    expect(empty, findsNothing);
    final banner = find.byKey(const Key('route-status-banner'));
    final refresh = find.byKey(const Key('routes-refresh-notice'));
    expect(banner, findsOneWidget);
    expect(find.text('Route status needs refresh'), findsOneWidget);
    expect(
      find.text('Check the latest route status before taking action.'),
      findsOneWidget,
    );
    expect(find.descendant(of: banner, matching: refresh), findsOneWidget);
    expect(
      find.descendant(of: banner, matching: find.text('Route support')),
      findsOneWidget,
    );

    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(reads, 2);
    expect(find.text('Unable to load pickup routes.'), findsOneWidget);
    expect(empty, findsNothing);

    failFleet = true;
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(reads, 3);
    expect(find.text('Unable to load pickup routes.'), findsOneWidget);
    expect(empty, findsNothing);
  });

  testWidgets(
    'pickup lifecycle refreshes detail and list after depot closure',
    (tester) async {
      // Synthetic transport only. This verifies UI wiring, not a DEV handover.
      var stage = 0, overviewReads = 0;
      final writes = <String>[];
      Map<String, dynamic> current() => {
        ...sample.fixture(start: false),
        'route_status': stage == 0
            ? 'AUTHORISED'
            : stage == 3
            ? 'COMPLETED'
            : 'IN_PROGRESS',
        'authorization_confirmed': stage < 3,
        'can_close': stage == 2,
        'pickup_count': 1,
        'total_load_kg': 15,
        'stops': [
          {
            ...(sample.fixture()['stops'] as List).first
                as Map<String, dynamic>,
            'task_status': stage == 0
                ? 'PLANNED'
                : stage == 1
                ? 'DISPATCHED'
                : 'COLLECTED',
            'can_start': stage == 0,
            'can_complete': stage == 1,
          },
        ],
      };
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          switch (name) {
            case 'get_my_routing_overview':
              overviewReads++;
              return {
                'contract': 'geolock.ngo-routing.v1',
                'ngo_id': 'synthetic-ngo',
                'eligible_tasks': [],
                'routes': [current()],
                'policy_id': 'policy',
                'authorization_enforced': true,
              };
            case 'list_my_vehicles':
              return {'vehicles': [], 'fleet_outcome': 'NO_FEASIBLE_PLAN'};
            case 'get_my_claim_cards_v2':
              // Direct pickup UI now requires fresh lease evidence as well as
              // route authority. Keep this lifecycle fixture executable.
              return sample.activeClaimCards(current());
            case 'get_my_authorized_route':
              expect(params, {'p_route': 'synthetic-route'});
              return current();
            case 'start_pickup':
              expect(stage, 0);
              expect(params, {'p_claim': 'claim-0'});
              stage = 1;
            case 'complete_pickup':
              expect(stage, 1);
              expect(params, {
                'p_claim': 'claim-0',
                'p_handover_confirmed': true,
              });
              stage = 2;
            case 'close_my_collected_route':
              expect(stage, 2);
              expect(params, {
                'p_route': 'synthetic-route',
                'p_depot_return_confirmed': true,
              });
              stage = 3;
            default:
              fail('Unexpected RPC: $name');
          }
          writes.add(name);
          return null;
        },
      );
      tester.view.physicalSize = const Size(1200, 2800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          home: NgoRoutesPage(
            repository: repo,
            mapBuilder: (_) => const SizedBox(height: 60),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final card = find.byType(PickupRouteCard);
      await tester.ensureVisible(card);
      await tester.tap(card);
      await tester.pumpAndSettle();
      expect(writes, isEmpty);
      await tester.ensureVisible(find.byKey(const Key('start-route')));
      await tester.tap(find.byKey(const Key('start-route')));
      await tester.pumpAndSettle();
      expect(stage, 1);
      expect(find.byKey(const Key('start-route')), findsNothing);
      await tester.tap(find.text('Complete pickup'));
      await tester.pumpAndSettle();
      expect(stage, 1); // Confirmation is required before mutation.
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(stage, 2);
      final close = find.text('Confirm depot return and close route');
      await tester.ensureVisible(close);
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(stage, 2);
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(
        find.text('Route completed. No further pickup actions.'),
        findsOneWidget,
      );
      expect(writes, [
        'start_pickup',
        'complete_pickup',
        'close_my_collected_route',
      ]);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(overviewReads, 2);
      expect(find.text('V2'), findsOneWidget);
      expect(find.widgetWithText(GeoStatusChip, 'Completed'), findsOneWidget);
      expect(find.textContaining('Route completed'), findsOneWidget);
      expect(writes.length, 3); // Returning to the list performs reads only.
      await tester.pumpWidget(const SizedBox());
    },
  );

  test('bounded detail reads preserve failures and deduplicate IDs', () async {
    var active = 0, peak = 0, calls = 0;
    final result = await loadRouteCardDetails(
      [
        for (var i = 0; i < 8; i++) {'route_id': '$i'},
        {'route_id': '0'},
      ],
      (id) async {
        active++;
        calls++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 2));
        active--;
        if (id == '2') throw StateError('unavailable');
        return {'route_id': id};
      },
    );
    expect(peak, 3);
    expect(calls, 8);
    expect(result.length, 7);
    expect(result.containsKey('2'), isFalse);
  });

  test('readiness requires authority, explicit flag and fresh evidence', () {
    final row = sample.fixture();
    expect(routeCardReadiness(row, fresh: true), 'Ready to start pickup');
    expect(routeCardReadiness(row, fresh: false), contains('Refresh'));
    expect(routeCardReadiness(null, fresh: true), contains('unavailable'));
    expect(
      routeCardReadiness(sample.fixture(authority: false), fresh: true),
      contains('not confirmed'),
    );
    expect(
      routeCardReadiness(sample.fixture(start: false), fresh: true),
      isNot('Ready to start pickup'),
    );
    expect(
      routeCardReadiness({
        ...sample.fixture(start: false),
        'dispatch_block_reason': 'REMAINING_ROUTE_INFEASIBLE',
      }, fresh: true),
      contains('leases'),
    );
    expect(
      routeCardReadiness(
        sample.fixture(start: false, complete: true),
        fresh: true,
      ),
      'Pickup in progress',
    );
  });

  for (final available in [true, false]) {
    testWidgets('route card display with detail available=$available', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(320, 740));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final row = sample.fixture();
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(1.2)),
            child: child!,
          ),
          home: Scaffold(
            body: PickupRouteCard(
              overview: row,
              detail: available ? row : null,
              fresh: true,
              onTap: () {},
            ),
          ),
        ),
      );
      expect(find.text(available ? 'V2' : 'Assigned vehicle'), findsOneWidget);
      expect(find.widgetWithText(GeoStatusChip, 'Authorised'), findsOneWidget);
      expect(find.text('Pickups'), findsOneWidget);
      expect(find.text(available ? '3' : '—'), findsOneWidget);
      expect(find.text(available ? '77 kg' : '— kg'), findsOneWidget);
      expect(find.text('8.11 km'), findsOneWidget);
      expect(find.text('44.41 min'), findsOneWidget);
      expect(find.text('Actual pickup start'), findsOneWidget);
      expect(
        find.textContaining(
          available ? 'Not started' : 'Route details unavailable',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      expect(
        find.textContaining('Ready to start pickup'),
        available ? findsOneWidget : findsNothing,
      );
      if (available) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PickupRouteCard(
                overview: row,
                detail: {...row, 'actual_started_at': '2026-12-31T18:15:00Z'},
                fresh: true,
                onTap: () {},
              ),
            ),
          ),
        );
        expect(
          find.textContaining(mytTimestamp('2026-12-31T18:15:00Z')!),
          findsOneWidget,
        );
      }
    });
  }

  testWidgets('route badges distinguish progress, closure and reconciliation', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var opens = 0;
    final row = {
      ...sample.fixture(start: false),
      'route_status': 'IN_PROGRESS',
    };
    for (final scenario in [
      (badge: 'In progress', tone: GeoTone.info, close: false, hold: false),
      (
        badge: 'Action required',
        tone: GeoTone.warning,
        close: true,
        hold: false,
      ),
      (
        badge: 'Reconciliation required',
        tone: GeoTone.warning,
        close: false,
        hold: true,
      ),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(1.2)),
            child: child!,
          ),
          home: Scaffold(
            body: PickupRouteCard(
              overview: row,
              detail: {...row, 'can_close': scenario.close},
              fresh: true,
              reconciliationRequired: scenario.hold,
              onTap: () => opens++,
            ),
          ),
        ),
      );
      final badge = find.widgetWithText(GeoStatusChip, scenario.badge);
      expect(tester.widget<GeoStatusChip>(badge).tone, scenario.tone);
      expect(
        tester.getTopLeft(badge).dx,
        greaterThan(tester.getTopLeft(find.text('V2')).dx),
      );
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('V2'));
    }
    expect(opens, 3);
  });

  for (final mode in ['assigned', 'empty', 'failed-read']) {
    final existing = mode != 'empty';
    final failed = mode == 'failed-read';
    testWidgets('confirmed empty eligibility: $mode', (tester) async {
      final operation = jsonEncode({
        'request_id': 'preserved-request',
        'status': 'authorized',
      });
      if (mode == 'assigned') {
        SharedPreferences.setMockInitialValues({
          'ngo_route_operation_synthetic-ngo': operation,
        });
      }
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final calls = <String>[];
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, _) async {
          calls.add(name);
          switch (name) {
            case 'list_my_vehicles':
              return {
                'vehicles': [
                  {
                    'vehicle_id': 'v2',
                    'ngo_user_id': 'synthetic-ngo',
                    'vehicle_label': 'V2',
                    'payload_capacity_kg': 500,
                    'active_flag': true,
                    'available_for_planning': true,
                    'eligible_for_planning': false,
                  },
                ],
                'fleet_outcome': 'NO_FEASIBLE_PLAN',
              };
            case 'get_my_routing_overview':
              return {
                'contract': 'geolock.ngo-routing.v1',
                'ngo_id': 'synthetic-ngo',
                'eligible_tasks': [],
                'routes': existing ? [sample.fixture()] : [],
                'policy_id': 'policy',
                'authorization_enforced': true,
              };
            case 'get_my_claim_cards_v2':
              return [];
            case 'get_my_authorized_route':
              if (failed) throw StateError('detail unavailable');
              return sample.fixture();
            default:
              throw StateError('Unexpected RPC: $name');
          }
        },
      );
      await tester.pumpWidget(
        MaterialApp(home: NgoRoutesPage(repository: repo)),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('No pickup routes yet.'),
        existing ? findsNothing : findsOneWidget,
      );
      expect(
        find.text(
          'No pickups available for a new route. Check your existing routes below.',
        ),
        findsOneWidget,
      );
      expect(
        find.text('Reserved'),
        existing && !failed ? findsOneWidget : findsNothing,
      );
      expect(
        tester
            .widget<CheckboxListTile>(find.byType(CheckboxListTile))
            .onChanged,
        isNull,
      );
      expect(
        find.textContaining('register an available vehicle'),
        findsNothing,
      );
      if (failed) {
        expect(
          find.textContaining('Route details unavailable'),
          findsOneWidget,
        );
        expect(find.textContaining('Ready to start pickup'), findsNothing);
      }
      if (mode == 'assigned') {
        // Wording updated by commit d88e73af ("update claimed detail page"):
        // the retained authorization is now shown as "Saved routing request"
        // with the shared saved-operation message.
        expect(find.text('Saved routing request'), findsOneWidget);
        expect(find.text('Route authorization confirmed.'), findsOneWidget);
        expect(find.text('Route setup needs attention.'), findsNothing);
        expect(
          (await SharedPreferences.getInstance()).getString(
            'ngo_route_operation_synthetic-ngo',
          ),
          operation,
        );
      }
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('generate-route')))
            .onPressed,
        isNull,
      );
      expect(
        calls.every(
          (c) => {
            'list_my_vehicles',
            'get_my_routing_overview',
            'get_my_claim_cards_v2',
            'get_my_authorized_route',
          }.contains(c),
        ),
        isTrue,
      );
      await tester.pumpWidget(const SizedBox());
    });
  }
}
