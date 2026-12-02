// Current pickup contact on Route details. Offline: injected repository,
// contact loader and dialer only.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/pickup_contact.dart';
import 'package:geolock_hub_app/routing/route_card_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'option_c_fake_backend.dart';

const _address = '422, Jalan E 2/3, Taman Ehsan, 52100 Kuala Lumpur, Selangor';

/// A started route: stop 1 is the current (dispatched) pickup, 2 and 3 are
/// upcoming.
Map<String, dynamic> _route({
  String currentSource = 'DIRECT_DONATION',
  int current = 0,
  Map<String, dynamic> currentOverrides = const {},
  Map<String, dynamic> routeOverrides = const {},
}) => {
  'contract': 'geolock.ngo-routing.v1',
  'ngo_id': 'synthetic-ngo',
  'route_id': 'synthetic-route',
  'snapshot_id': 'synthetic-snapshot',
  'candidate_id': 'synthetic-candidate',
  'vehicle_id': 'v2',
  'route_status': 'IN_PROGRESS',
  'authorization_confirmed': true,
  'validation_status': 'ATTESTED',
  'vehicle_label': 'V2',
  'total_distance_km': 8.1,
  'total_duration_min': 44.4,
  'total_load_kg': 77.0,
  'pickup_count': 3,
  'pickup_location_count': 3,
  'departure_at': '2026-10-28T16:51:13Z',
  'actual_started_at': '2026-10-28T16:51:14Z',
  'depot_road_node_id': '1755847853',
  'depot': {'latitude': 3.21755, 'longitude': 101.62384},
  'can_close': false,
  'can_cancel': false,
  'stops': [
    for (var i = 0; i < 3; i++)
      {
        'task_id': 'task-$i',
        'claim_id': 'claim-$i',
        'stop_order': i + 1,
        'title': ['Rice bags', 'Winter clothes', 'Books'][i],
        'load_kg': [15, 12, 50][i],
        'task_status': i < current
            ? 'COLLECTED'
            : (i == current ? 'DISPATCHED' : 'PLANNED'),
        'source_type': i == current ? currentSource : 'DIRECT_DONATION',
        'pickup_road_node_id': 'node-$i',
        'pickup_latitude': 3.22 + i * .001,
        'pickup_longitude': 101.62,
        'pickup_address': _address,
        'actual_started_at': i <= current ? '2026-10-28T16:51:14Z' : null,
        'planned_arrival': '2026-10-28T17:0$i:00Z',
        'can_start': false,
        'can_complete': i == current,
        if (i == current) ...currentOverrides,
      },
  ],
  ...routeOverrides,
};

List<Map<String, dynamic>> _claims(
  Map<String, dynamic> route,
  Duration leaseRemaining,
) {
  final now = DateTime.now().toUtc();
  return [
    for (final stop in route['stops'] as List<Map<String, dynamic>>)
      {
        'claim_id': stop['claim_id'],
        'listing_id': 'listing-${stop['stop_order']}',
        'claim_status': 'ACTIVE',
        'lease_id': 'lease-${stop['stop_order']}',
        'lease_status': 'ACTIVE',
        'lease_expires_at': now.add(leaseRemaining).toIso8601String(),
        'task_status': stop['task_status'] == 'COLLECTED'
            ? 'DISPATCHED'
            : stop['task_status'],
        'source_type': stop['source_type'],
        'server_now': now.toIso8601String(),
        'lease_is_expired': false,
        'lease_recovery_pending': false,
      },
  ];
}

class _Harness {
  _Harness(this.route);
  Map<String, dynamic> route;
  Object? routeError;
  Map<String, dynamic>? claimedDetail;
  Duration leaseRemaining = const Duration(hours: 1);
  final rpcCalls = <String>[];
  final contactCalls = <String>[];
  final dialed = <Uri>[];
  Future<PickupContact> Function(String task) contact = (task) async =>
      PickupContact(
        taskId: task,
        sourceType: 'DIRECT_DONATION',
        name: 'Aisyah Rahman',
        phone: '0123456789',
      );

  NgoRoutingRepository get repository => NgoRoutingRepository(
    identity: () => 'synthetic-ngo',
    rpc: (name, params) async {
      rpcCalls.add(name);
      if (name == 'get_my_claim_cards_v2') {
        return _claims(route, leaseRemaining);
      }
      if (name == 'get_claimed_listing_detail' &&
          claimedDetail != null &&
          claimedDetail!['claim_id'] == params['p_claim']) {
        return claimedDetail;
      }
      expect(name, 'get_my_authorized_route');
      if (routeError != null) throw routeError!;
      return route;
    },
  );

  Widget page({double textScale = 1, bool useContactLoader = true}) =>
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
          mapBuilder: (_) => const SizedBox(height: 40),
          contactLoader: !useContactLoader
              ? null
              : (routeId, task) {
                  expect(routeId, 'synthetic-route');
                  contactCalls.add(task);
                  return contact(task);
                },
          dialer: (uri) async {
            dialed.add(uri);
            return true;
          },
        ),
      );
}

Future<void> _size(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Finder _panel(String task) => find.byKey(ValueKey('pickup-contact-$task'));
Finder get _anyPanel => find.byKey(const Key('pickup-contact-heading'));

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(finder, 200);
  await tester.pumpAndSettle();
}

Future<void> _done(WidgetTester tester) async =>
    tester.pumpWidget(const SizedBox());

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final startNew in [false, true]) {
    final entry = startNew ? 'Start Route' : 'Your pickup routes';
    testWidgets('$entry requests contact only for its current pickup', (
      tester,
    ) async {
      await _size(tester, const Size(1000, 2600));
      final backend = Backend();
      if (!startNew) {
        backend.routeId = 'route';
        backend.states[0] = 'COLLECTED';
        backend.states[1] = 'DISPATCHED';
      }
      final taskId = startNew ? 't0' : 't1';
      final sourceType = startNew ? 'HUB_BATCH' : 'DIRECT_DONATION';
      final contactRequests = <Map<String, dynamic>>[];
      Map<String, dynamic> route() {
        final detail = backend.detail();
        return {
          ...detail,
          'stops': [
            for (final stop in routingRows(detail['stops']))
              {
                ...stop,
                'source_type': sourceType,
                if (startNew && stop['task_status'] == 'PLANNED') ...{
                  'projected_feasible': false,
                  'projection_reason': 'SERVICE_WINDOW',
                },
              },
          ],
        };
      }

      final repository = NgoRoutingRepository(
        identity: () => ngo,
        planner: backend.plan,
        rpc: (name, params) async {
          switch (name) {
            case 'get_my_claim_cards_v2':
              return _claims(route(), const Duration(hours: 1));
            case 'get_my_authorized_route':
              return route();
            case 'get_my_current_pickup_contact':
              contactRequests.add(params);
              return [
                {
                  'task_id': params['p_task'],
                  'source_type': sourceType,
                  'contact_name': 'Pickup contact fixture',
                  'contact_phone': '0123456789',
                },
              ];
            default:
              return backend.rpc(name, params);
          }
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: NgoRoutesPage(
            repository: repository,
            mapBuilder: (_) => const SizedBox(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(contactRequests, isEmpty);
      if (startNew) {
        await tester.tap(find.byType(CheckboxListTile));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('generate-route')));
        await tester.pumpAndSettle();
        final start = find.byKey(const Key('start-generated-route'));
        await tester.ensureVisible(start);
        expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
        await tester.tap(start);
      } else {
        final card = find.byType(PickupRouteCard);
        await tester.ensureVisible(card);
        await tester.tap(card);
      }
      await tester.pumpAndSettle();
      expect(find.text('Route details'), findsOneWidget);
      await _reveal(tester, _panel(taskId));
      expect(
        find.text(startNew ? 'Hub contact' : 'Donor contact'),
        findsOneWidget,
      );
      expect(find.text('Pickup contact fixture'), findsOneWidget);
      expect(_anyPanel, findsOneWidget);
      expect(contactRequests, [
        {'p_route': 'route', 'p_task': taskId},
      ]);
      if (startNew) {
        expect(
          find.text(
            'This pickup can no longer finish inside the allowed pickup window.',
          ),
          findsOneWidget,
        );
        final complete = find.widgetWithText(FilledButton, 'Complete pickup');
        await tester.ensureVisible(complete.first);
        await tester.tap(complete.first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();
        expect(backend.states, ['COLLECTED', 'DISPATCHED']);
        expect(_panel('t0'), findsNothing);
        expect(_panel('t1'), findsOneWidget);
        expect(contactRequests, [
          {'p_route': 'route', 'p_task': 't0'},
          {'p_route': 'route', 'p_task': 't1'},
        ]);
      }
      await _done(tester);
    });
  }

  group('phone rules', () {
    test('only valid numbers can be dialled; separators are removed', () {
      expect(dialablePickupPhone('012-345 6789'), '0123456789');
      expect(dialablePickupPhone('+60 (3) 1234-5678'), '+60312345678');
      for (final bad in [
        null,
        '',
        '   ',
        'call me',
        '12345678',
        '+6012345678901234567',
        '01234x5678',
        7,
      ]) {
        expect(dialablePickupPhone(bad), isNull, reason: '$bad');
      }
      expect(pickupDialerUri('+60312345678').toString(), 'tel:+60312345678');
    });

    test('a contact row keeps only its four fields, blanks become null', () {
      final contact = PickupContact.fromRow({
        'task_id': 'task-0',
        'source_type': 'HUB_BATCH',
        'contact_name': '  ',
        'contact_phone': null,
      });
      expect(contact.taskId, 'task-0');
      expect(contact.isHub, isTrue);
      expect(contact.name, isNull);
      expect(contact.dialablePhone, isNull);
    });
  });

  group('which stop may show a contact', () {
    test('only the authorized, dispatched, completable current stop', () {
      expect(pickupContactStop(_route())?['task_id'], 'task-0');
      expect(pickupContactStop(_route(current: 1))?['task_id'], 'task-1');
      expect(pickupContactStop(null), isNull);
      for (final route in [
        _route(routeOverrides: {'authorization_confirmed': false}),
        _route(routeOverrides: {'route_status': 'AUTHORISED'}),
        _route(routeOverrides: {'route_status': 'COMPLETED'}),
        _route(currentOverrides: {'can_complete': false}),
        _route(currentOverrides: {'task_status': 'PLANNED'}),
        _route(currentOverrides: {'needs_reconciliation': true}),
        _route(currentOverrides: {'lease_expired_pending_recovery': true}),
        _route(currentOverrides: {'deferred_for_reconciliation': true}),
        _route(currentOverrides: {'deferred_status': 'RESOLVED_UNCOLLECTED'}),
        _route(currentOverrides: {'detached': true}),
        _route(current: 3),
      ]) {
        expect(pickupContactStop(route), isNull);
      }
    });
  });

  group('repository', () {
    test('asks for the given route and task and checks the reply', () async {
      Map<String, dynamic>? sent;
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          expect(name, 'get_my_current_pickup_contact');
          sent = params;
          return [
            {
              'task_id': params['p_task'],
              'source_type': 'DIRECT_DONATION',
              'contact_name': 'Aisyah Rahman',
              'contact_phone': '0123456789',
            },
          ];
        },
      );
      final contact = await repo.currentPickupContact('route-1', 'task-1');
      expect(sent, {'p_route': 'route-1', 'p_task': 'task-1'});
      expect(contact.name, 'Aisyah Rahman');
    });

    test('a reply for another stop or several rows is rejected', () async {
      for (final reply in [
        [
          {'task_id': 'other', 'source_type': 'DIRECT_DONATION'},
        ],
        <Object>[],
        [
          {'task_id': 'task-1'},
          {'task_id': 'task-1'},
        ],
      ]) {
        final repo = NgoRoutingRepository(
          identity: () => 'synthetic-ngo',
          rpc: (_, _) async => reply,
        );
        await expectLater(
          repo.currentPickupContact('route-1', 'task-1'),
          throwsA(isA<FormatException>()),
        );
      }
    });
  });

  group('Route details', () {
    testWidgets(
      'donor contact sits in the current pickup, below the address and above Complete pickup',
      (tester) async {
        await _size(tester, const Size(1080, 2400));
        final h = _Harness(_route());
        await tester.pumpWidget(h.page());
        await tester.pumpAndSettle();
        await _reveal(tester, _panel('task-0'));
        expect(find.text('Donor contact'), findsOneWidget);
        expect(find.text('Aisyah Rahman'), findsOneWidget);
        expect(find.text('0123456789'), findsOneWidget);
        expect(find.byKey(const Key('pickup-contact-call')), findsOneWidget);
        final panelTop = tester.getTopLeft(_panel('task-0')).dy;
        expect(find.text('Full name'), findsOneWidget);
        expect(find.text('Phone'), findsOneWidget);
        expect(find.text('Hub name'), findsNothing);
        final address = find.text(_address);
        expect(address, findsOneWidget);
        final complete = find.widgetWithText(FilledButton, 'Complete pickup');
        expect(tester.getTopLeft(address).dy, lessThan(panelTop));
        expect(
          tester.getBottomLeft(_panel('task-0')).dy,
          lessThan(tester.getTopLeft(complete.first).dy),
        );
        // Upcoming stops never show or request a contact.
        expect(_panel('task-1'), findsNothing);
        expect(_panel('task-2'), findsNothing);
        expect(_anyPanel, findsOneWidget);
        expect(h.contactCalls, ['task-0']);
        // Complete pickup keeps its own rule: enabled for the current stop only.
        expect(
          tester.widget<FilledButton>(complete.first).onPressed,
          isNotNull,
        );
        expect(tester.widget<FilledButton>(complete.at(1)).onPressed, isNull);
        await _done(tester);
      },
    );

    testWidgets('legacy hub contact names the hub without inventing an admin', (
      tester,
    ) async {
      await _size(tester, const Size(1080, 2400));
      final h = _Harness(_route(currentSource: 'HUB_BATCH'))
        ..contact = (task) async => PickupContact.fromRow({
          'task_id': task,
          'source_type': 'HUB_BATCH',
          'contact_name': 'Kepong Community Hub',
          'contact_phone': '+60312345678',
        });
      await tester.pumpWidget(h.page());
      await tester.pumpAndSettle();
      await _reveal(tester, _panel('task-0'));
      expect(find.text('Hub contact'), findsOneWidget);
      expect(find.text('Donor contact'), findsNothing);
      expect(find.text('Hub name'), findsOneWidget);
      expect(find.text('Full name'), findsNothing);
      expect(find.text('Kepong Community Hub'), findsOneWidget);
      expect(find.text('+60312345678'), findsOneWidget);
      await _done(tester);
    });

    testWidgets(
      'current Hub uses a verified full address from its claim detail',
      (tester) async {
        await _size(tester, const Size(1080, 2400));
        const hubAddress = '12, Jalan Setia, 52100 Kuala Lumpur, Malaysia';
        final h =
            _Harness(
                _route(
                  currentSource: 'HUB_BATCH',
                  currentOverrides: {'pickup_address': null},
                ),
              )
              ..claimedDetail = {
                'claim_id': 'claim-0',
                'listing_id': 'listing-1',
                'source_type': 'HUB_BATCH',
                'pickup_address': hubAddress,
              }
              ..contact = (task) async => PickupContact.fromRow({
                'task_id': task,
                'source_type': 'HUB_BATCH',
                'contact_name': 'Nur Aisyah',
                'hub_name': 'Kepong Community Hub',
                'contact_phone': '+60312345678',
              });
        await tester.pumpWidget(h.page());
        await tester.pumpAndSettle();
        await _reveal(tester, _panel('task-0'));
        expect(find.text(hubAddress), findsOneWidget);
        expect(find.text(_address), findsNothing);
        expect(find.text('Full name'), findsOneWidget);
        expect(find.text('Nur Aisyah'), findsOneWidget);
        expect(find.text('Hub name'), findsOneWidget);
        expect(find.text('Kepong Community Hub'), findsOneWidget);
        await _done(tester);
      },
    );

    testWidgets(
      'current pickup actions share a row and No handover opens its existing sheet',
      (tester) async {
        await _size(tester, const Size(360, 800));
        final h = _Harness(_route(currentOverrides: {'pickup_address': null}));
        await tester.pumpWidget(h.page());
        await tester.pumpAndSettle();
        final secondary = find.widgetWithText(OutlinedButton, 'No handover');
        await _reveal(tester, secondary);
        expect(find.text('Address unavailable'), findsOneWidget);
        expect(find.text(_address), findsNothing);
        final primary = find
            .widgetWithText(FilledButton, 'Complete pickup')
            .first;
        expect(tester.getTopLeft(primary).dy, tester.getTopLeft(secondary).dy);
        expect(
          tester.getTopLeft(primary).dx,
          lessThan(tester.getTopLeft(secondary).dx),
        );
        final before = List.of(h.rpcCalls);
        await tester.tap(secondary);
        await tester.pumpAndSettle();
        final sheet = find.text('Report unsuccessful pickup');
        expect(sheet, findsOneWidget);
        Navigator.of(tester.element(sheet)).pop();
        await tester.pumpAndSettle();
        expect(h.rpcCalls, before);
        await _done(tester);
      },
    );

    testWidgets('a pickup window warning does not suppress authorized contact', (
      tester,
    ) async {
      await _size(tester, const Size(1080, 2400));
      final h = _Harness(
        _route(
          currentOverrides: {
            'projected_completion': '2026-10-28T17:10:00Z',
            'projected_feasible': false,
            'projection_reason': 'SERVICE_WINDOW',
          },
        ),
      );
      await tester.pumpWidget(h.page());
      await tester.pumpAndSettle();
      await _reveal(tester, find.byKey(const Key('stop-infeasible-task-0')));
      expect(
        find.text(
          'This pickup may not finish inside the allowed pickup window. If you collected the items, complete the pickup.',
        ),
        findsOneWidget,
      );
      expect(find.text('Donor contact'), findsOneWidget);
      expect(h.contactCalls, ['task-0']);
      await _done(tester);
    });

    testWidgets('Call opens the dialer with the number and nothing else', (
      tester,
    ) async {
      await _size(tester, const Size(1080, 2400));
      final h = _Harness(_route());
      await tester.pumpWidget(h.page());
      await tester.pumpAndSettle();
      await _reveal(tester, find.byKey(const Key('pickup-contact-call')));
      final before = List.of(h.rpcCalls);
      await tester.tap(find.byKey(const Key('pickup-contact-call')));
      await tester.pumpAndSettle();
      expect(h.dialed, [Uri(scheme: 'tel', path: '0123456789')]);
      expect(h.rpcCalls, before, reason: 'calling never writes anything');
      await _done(tester);
    });

    testWidgets('missing name and invalid phone: labelled, no Call', (
      tester,
    ) async {
      await _size(tester, const Size(1080, 2400));
      for (final phone in [null, 'call me', '12345']) {
        final h = _Harness(_route())
          ..contact = (task) async => PickupContact(
            taskId: task,
            sourceType: 'DIRECT_DONATION',
            phone: phone,
          );
        await tester.pumpWidget(h.page());
        await tester.pumpAndSettle();
        await _reveal(tester, _panel('task-0'));
        expect(find.text('Name not provided'), findsOneWidget);
        expect(find.text('No valid phone number'), findsOneWidget);
        expect(find.byKey(const Key('pickup-contact-call')), findsNothing);
        await _done(tester);
      }
    });

    testWidgets(
      'completed, expired, reconciliation and unauthorized stops never request or show a contact',
      (tester) async {
        await _size(tester, const Size(1080, 2400));
        for (final route in [
          _route(current: 3),
          _route(currentOverrides: {'can_complete': false}),
          _route(currentOverrides: {'lease_expired_pending_recovery': true}),
          _route(currentOverrides: {'needs_reconciliation': true}),
          _route(currentOverrides: {'deferred_for_reconciliation': true}),
          _route(routeOverrides: {'authorization_confirmed': false}),
          _route(routeOverrides: {'route_status': 'AUTHORISED'}),
        ]) {
          final h = _Harness(route);
          await tester.pumpWidget(h.page());
          await tester.pumpAndSettle();
          expect(h.contactCalls, isEmpty);
          expect(_anyPanel, findsNothing);
          await _done(tester);
        }
      },
    );

    testWidgets(
      'refresh moves the contact to the new current stop; old contact is gone',
      (tester) async {
        await _size(tester, const Size(1080, 2400));
        final h = _Harness(_route())
          ..contact = (task) async => PickupContact(
            taskId: task,
            sourceType: 'DIRECT_DONATION',
            name: 'Donor of $task',
            phone: '0123456789',
          );
        await tester.pumpWidget(h.page());
        await tester.pumpAndSettle();
        await _reveal(tester, _panel('task-0'));
        expect(find.text('Donor of task-0'), findsOneWidget);
        h.route = _route(current: 1);
        await tester.tap(find.widgetWithIcon(IconButton, Icons.refresh));
        await tester.pumpAndSettle();
        await _reveal(tester, _panel('task-1'));
        expect(find.text('Donor of task-1'), findsOneWidget);
        expect(find.text('Donor of task-0'), findsNothing);
        expect(_panel('task-0'), findsNothing);
        expect(h.contactCalls, ['task-0', 'task-1']);
        await _done(tester);
      },
    );

    testWidgets('losing authorization on refresh removes the contact', (
      tester,
    ) async {
      await _size(tester, const Size(1080, 2400));
      final h = _Harness(_route());
      await tester.pumpWidget(h.page());
      await tester.pumpAndSettle();
      await _reveal(tester, _panel('task-0'));
      h.route = _route(routeOverrides: {'authorization_confirmed': false});
      await tester.tap(find.widgetWithIcon(IconButton, Icons.refresh));
      await tester.pumpAndSettle();
      expect(_anyPanel, findsNothing);
      expect(find.text('Aisyah Rahman'), findsNothing);
      expect(h.contactCalls, ['task-0']);
      await _done(tester);
    });

    testWidgets('a failed refresh does not leave the earlier contact visible', (
      tester,
    ) async {
      await _size(tester, const Size(1080, 2400));
      final h = _Harness(_route());
      await tester.pumpWidget(h.page());
      await tester.pumpAndSettle();
      await _reveal(tester, _panel('task-0'));
      h.routeError = StateError('offline');
      await tester.tap(find.widgetWithIcon(IconButton, Icons.refresh));
      await tester.pumpAndSettle();
      expect(_anyPanel, findsNothing);
      expect(find.text('Aisyah Rahman'), findsNothing);
      await _done(tester);
    });

    testWidgets('the contact disappears when the route read expires (30 s)', (
      tester,
    ) async {
      await _size(tester, const Size(1080, 2400));
      final h = _Harness(_route());
      await tester.pumpWidget(h.page());
      await tester.pumpAndSettle();
      await _reveal(tester, _panel('task-0'));
      await tester.pump(const Duration(seconds: 31));
      await tester.pumpAndSettle();
      expect(_anyPanel, findsNothing);
      expect(find.text('Aisyah Rahman'), findsNothing);
      final complete = find.widgetWithText(FilledButton, 'Complete pickup');
      expect(tester.widget<FilledButton>(complete.first).onPressed, isNull);
      await _done(tester);
    });

    testWidgets(
      'route-details repository argument suppresses the contact RPC without disabling completion',
      (tester) async {
        await _size(tester, const Size(1080, 2400));
        final h = _Harness(_route());
        await tester.pumpWidget(h.page(useContactLoader: false));
        await tester.pumpAndSettle();
        final complete = find.widgetWithText(FilledButton, 'Complete pickup');
        await _reveal(tester, complete.first);
        expect(
          tester.widget<FilledButton>(complete.first).onPressed,
          isNotNull,
        );
        expect(_anyPanel, findsNothing);
        expect(h.rpcCalls, isNot(contains('get_my_current_pickup_contact')));
        await _done(tester);
      },
    );

    testWidgets('hub contact clears before its lease ends on a fresh route', (
      tester,
    ) async {
      await _size(tester, const Size(1080, 2400));
      final h = _Harness(_route(currentSource: 'HUB_BATCH'))
        ..leaseRemaining = const Duration(seconds: 6)
        ..contact = (task) async => PickupContact(
          taskId: task,
          sourceType: 'HUB_BATCH',
          hubName: 'Taman Ehsan Hub',
          phone: '+60312345678',
        );
      await tester.pumpWidget(h.page());
      await tester.pumpAndSettle();
      await _reveal(tester, _panel('task-0'));
      expect(find.text('Taman Ehsan Hub'), findsOneWidget);

      await tester.pump(const Duration(seconds: 4));
      expect(_anyPanel, findsNothing);
      expect(find.text('+60312345678'), findsNothing);
      final complete = find.widgetWithText(FilledButton, 'Complete pickup');
      expect(tester.widget<FilledButton>(complete.first).onPressed, isNotNull);
      await _done(tester);
    });

    testWidgets(
      'loading, then a failed contact read: message only, Complete pickup unaffected',
      (tester) async {
        await _size(tester, const Size(1080, 2400));
        final pending = Completer<PickupContact>();
        final h = _Harness(_route())..contact = (_) => pending.future;
        await tester.pumpWidget(h.page());
        // Don't settle a pending spinner: advancing the fake clock until the
        // animation stops would expire the route's protected read.
        await tester.pump();
        final loading = find.byKey(const Key('pickup-contact-loading'));
        await tester.scrollUntilVisible(loading, 200);
        expect(loading, findsOneWidget);
        expect(find.text('Donor contact'), findsOneWidget);
        final complete = find.widgetWithText(FilledButton, 'Complete pickup');
        expect(
          tester.widget<FilledButton>(complete.first).onPressed,
          isNotNull,
        );
        pending.completeError(StateError('PICKUP_CONTACT_UNAVAILABLE'));
        await tester.pumpAndSettle();
        expect(loading, findsNothing);
        expect(find.byKey(const Key('pickup-contact-error')), findsOneWidget);
        expect(find.byKey(const Key('pickup-contact-call')), findsNothing);
        expect(
          tester.widget<FilledButton>(complete.first).onPressed,
          isNotNull,
        );
        await _done(tester);
      },
    );

    testWidgets('fits a small Android screen with large text', (tester) async {
      await _size(tester, const Size(320, 640));
      final loading = find.byKey(const Key('pickup-contact-loading'));
      final call = find.byKey(const Key('pickup-contact-call'));
      for (final hub in [false, true]) {
        final source = hub ? 'HUB_BATCH' : 'DIRECT_DONATION';
        final name = hub
            ? 'Persatuan Kebajikan Komuniti Taman Ehsan Kepong Hub'
            : 'Nur Aisyah binti Abdul Rahman Shahrizal';
        for (final phone in ['+601234567890123', null]) {
          final pending = Completer<PickupContact>();
          final h = _Harness(_route(currentSource: source))
            ..contact = (_) => pending.future;
          await tester.pumpWidget(h.page(textScale: 1.3));
          await tester.pump();
          await tester.scrollUntilVisible(loading, 180);
          expect(loading, findsOneWidget);
          expect(tester.takeException(), isNull);

          pending.complete(
            PickupContact(
              taskId: 'task-0',
              sourceType: source,
              name: hub ? null : name,
              hubName: hub ? name : null,
              phone: phone,
            ),
          );
          await tester.pumpAndSettle();
          final phoneText = find.text(phone ?? 'No valid phone number');
          await _reveal(tester, phone == null ? phoneText : call);
          expect(find.text(name), findsOneWidget);
          expect(phoneText, findsOneWidget);
          if (phone == null) {
            expect(call, findsNothing);
          } else {
            expect(
              tester.getTopLeft(call).dx,
              greaterThan(tester.getTopLeft(phoneText).dx),
            );
          }
          expect(tester.takeException(), isNull);
          await _done(tester);
        }
      }
    });
  });
}
