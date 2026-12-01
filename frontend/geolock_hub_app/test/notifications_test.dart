import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/hub_admin/hub_admin_controller.dart';
import 'package:geolock_hub_app/hub_admin/hub_notification_page.dart';
import 'package:geolock_hub_app/hub_admin/hub_service.dart';
import 'package:geolock_hub_app/notifications/notification_feed.dart';
import 'package:geolock_hub_app/notifications/notification_page.dart';
import 'package:geolock_hub_app/notifications/notification_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

const donation = '00000000-0000-4000-8000-000000000001';
const claim = '00000000-0000-4000-8000-000000000002';
const listing = '00000000-0000-4000-8000-000000000003';
const caseId = '00000000-0000-4000-8000-000000000004';
const route = '00000000-0000-4000-8000-000000000005';
const task = '00000000-0000-4000-8000-000000000006';
const other = '00000000-0000-4000-8000-000000000007';
const reservation = '00000000-0000-4000-8000-000000000008';
const time = '2026-12-01T01:00:00Z';
const recent = '2026-12-01T03:00:00Z';
const claimRow = {
  'claim_id': claim,
  'claimed_at': time,
  'title': 'Bread',
  'listing_id': listing,
  'source_type': 'DIRECT_DONATION',
};
const caseRow = {
  'case_id': caseId,
  'claim_id': claim,
  'donation_id': donation,
  'listing_id': listing,
  'source_type': 'DIRECT_DONATION',
  'case_status': 'OPEN',
  'opened_at': recent,
};

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<List<NotificationEvent>> donorFeed() => NotificationRepository(
    role: NotificationRole.donor,
    owner: 'donor',
    identity: () => 'donor',
    rpc: (name, args) async => switch (name) {
      'get_my_donation_dashboard_v3' => [
        for (var i = 0; i < 2; i++)
          {
            'donation_id': donation,
            'created_at': time,
            'title': 'Bread',
            'collection_path': 'HUB_COLLECTION',
            'reservation_status': 'CONSUMED',
          },
        {'donation_id': other, 'created_at': '2026-12-01 12:00:00'},
      ],
      'get_my_reconciliation_cases' => [
        {...caseRow, 'donation_id': route},
        {...caseRow, 'source_type': 'HUB_BATCH'},
      ],
      'get_my_hub_dropoff' => {
        'donation_id': args['p_donation'],
        'collection_path': 'HUB_COLLECTION',
        'reservation': {
          'reservation_id': reservation,
          'reserved_at': time,
          'received_at': recent,
          'status': 'RECEIVED',
        },
      },
      _ => throw StateError('Unexpected read $name'),
    },
  ).load();

  Future<List<NotificationEvent>> ngoFeed({
    String routeOwner = 'ngo',
    List<String>? routeReads,
  }) => NotificationRepository(
    role: NotificationRole.ngo,
    owner: 'ngo',
    identity: () => 'ngo',
    rpc: (name, args) async => switch (name) {
      'get_my_claim_cards_v2' => [claimRow, claimRow],
      'get_my_reconciliation_cases' => [
        caseRow,
        {...caseRow, 'claim_id': other},
      ],
      'get_my_routing_overview' => {
        'contract': 'geolock.ngo-routing.v1',
        'ngo_id': 'ngo',
        'routes': [
          {'route_id': route, 'route_status': 'IN_PROGRESS'},
          {'route_id': other, 'route_status': 'PROPOSED'},
        ],
      },
      'get_my_authorized_route' => () {
        routeReads?.add(args['p_route'] as String);
        return {
          'contract': 'geolock.ngo-routing.v1',
          'ngo_id': routeOwner,
          'route_id': route,
          'stops': [
            {'claim_id': claim, 'task_id': task, 'actual_started_at': recent},
            {'claim_id': other, 'task_id': other, 'actual_started_at': recent},
            {'claim_id': claim, 'task_id': listing, 'planned_arrival': recent},
          ],
        };
      }(),
      _ => throw StateError('Unexpected read $name'),
    },
  ).load();

  test(
    'donor events use owned, timestamped reads and deduplicate stable IDs',
    () async {
      expect((await donorFeed()).map((e) => e.type), [
        'DONATION_RECEIVED',
        'DROP_OFF_BOOKED',
        'DONATION_SUBMITTED',
      ]);
      final repository = NotificationRepository(
        role: NotificationRole.donor,
        owner: 'donor',
        identity: () => 'donor',
        rpc: (name, _) async => name == 'get_my_reconciliation_cases'
            ? [caseRow]
            : [
                {
                  'donation_id': donation,
                  'collection_path': 'DIRECT_PICKUP',
                  'created_at': time,
                },
              ],
      );
      final events = await repository.load();
      expect(
        events.first.target?.destination,
        NotificationDestination.donorReconciliation,
      );
    },
  );

  test(
    'NGO verifies route ownership and only uses recorded pickup starts',
    () async {
      final routeReads = <String>[];
      final events = await ngoFeed(routeReads: routeReads);
      expect(routeReads, [route]);
      expect(events.map((event) => event.type), [
        'PICKUP_STARTED',
        'HANDOVER_REVIEW',
        'CLAIM_CONFIRMED',
      ]);
      expect(events.first.target?.destination, NotificationDestination.route);
      await expectLater(ngoFeed(routeOwner: 'other'), throwsFormatException);
    },
  );

  test('an account switch rejects an in-flight result', () async {
    var owner = 'first';
    final response = Completer<Object?>();
    final repo = NotificationRepository(
      role: NotificationRole.donor,
      owner: owner,
      identity: () => owner,
      rpc: (name, _) async =>
          name == 'get_my_donation_dashboard_v3' ? response.future : [],
    );
    final result = repo.load();
    owner = 'second';
    response.complete([
      {'donation_id': donation, 'created_at': time},
    ]);
    await expectLater(result, throwsStateError);
  });

  test(
    'grouping changes at Malaysia midnight, independently of device zone',
    () {
      final event = DateTime.parse('2026-11-24T16:30:00Z');
      expect(
        notificationGroup(event, DateTime.parse('2026-12-01T15:59:59Z')),
        'This week',
      );
      expect(
        notificationGroup(event, DateTime.parse('2026-12-01T16:00:00Z')),
        'Earlier',
      );
    },
  );

  for (final (load, title) in [
    (donorFeed, 'Donation submitted'),
    (ngoFeed, 'Pickup started'),
  ]) {
    testWidgets(
      'shared page renders $title without overflow at large text size',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(320, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(1.8)),
              child: child!,
            ),
            home: NotificationPage(
              load: load,
              isCurrent: () => true,
              buildDestination: (_) => null,
              now: () => DateTime.parse('2026-12-01T04:00:00Z'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(find.text(title), 150);
        expect(find.text(title), findsOneWidget);
        final card = find.ancestor(
          of: find.text(title),
          matching: find.byType(Card),
        );
        expect(
          tester
              .widget<InkWell>(
                find.descendant(of: card, matching: find.byType(InkWell)),
              )
              .onTap,
          isNull,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'shared feed handles loading, retry, refresh and account switching',
    (tester) async {
      var current = true;
      var reads = 0;
      final changes = StreamController<void>.broadcast();
      addTearDown(changes.close);
      final first = Completer<List<NotificationEvent>>();
      final item = NotificationEvent(
        key: 'one',
        type: 'DONATION_SUBMITTED',
        title: 'Owned event',
        message: 'Test message',
        occurredAt: DateTime.parse(time),
        target: (destination: NotificationDestination.donation, id: donation),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: NotificationPage(
            load: () async {
              reads++;
              if (reads == 1) return first.future;
              if (reads == 2) return [];
              return [item, item];
            },
            isCurrent: () => current,
            identityChanges: changes.stream,
            buildDestination: (_) =>
                const Scaffold(body: Text('Owned destination')),
          ),
        ),
      );
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      first.completeError(StateError('Read failed'));
      await tester.pumpAndSettle();
      expect(find.text('Could not load'), findsOneWidget);
      expect(find.textContaining('Read failed'), findsNothing);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.text('No notifications yet'), findsOneWidget);
      expect(find.byType(Card), findsNothing);
      await tester.drag(find.byType(ListView), const Offset(0, 450));
      await tester.pumpAndSettle();
      expect(find.text('Owned event'), findsOneWidget);
      await tester.tap(find.text('Owned event'));
      await tester.pumpAndSettle();
      expect(find.text('Owned destination'), findsOneWidget);
      Navigator.of(tester.element(find.text('Owned destination'))).pop();
      await tester.pumpAndSettle();
      current = false;
      changes.add(null);
      await tester.pumpAndSettle();
      expect(find.text('Owned event'), findsNothing);
      expect(
        find.text('Account changed. Reopen Notifications.'),
        findsOneWidget,
      );
    },
  );

  testWidgets('Hub adapter preserves all event codes and marks its bell seen', (
    tester,
  ) async {
    const types = [
      'DROP_OFF_BOOKED',
      'DROP_OFF_EXPIRED',
      'DROP_OFF_CANCELLED',
      'DONATION_RECEIVED',
      'BATCH_PUBLISHED',
      'BATCH_CLAIMED',
      'PICKUP_STARTED',
      'BATCH_COLLECTED',
      'CLAIM_ENDED',
      'HANDOVER_REVIEW',
    ];
    final activity = [
      for (final type in types)
        HubActivity.fromRow({
          'event_key': type,
          'event_type': type,
          'occurred_at': time,
          'title': type,
          'message': 'Original $type',
          'needs_action': type == types.first,
        }),
    ];
    final controller = HubAdminController(HubSummary.fromRow({'hub_id': 'hub'}))
      ..unreadCount = 10;
    addTearDown(controller.dispose);
    await tester.binding.setSurfaceSize(const Size(320, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: HubNotificationPage(
          controller: controller,
          identity: () => 'admin',
          activityLoader: (hub) async {
            expect(hub, 'hub');
            return activity;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final type in types) {
      expect(find.text('Original $type'), findsOneWidget);
    }
    expect(find.text('Action needed'), findsOneWidget);
    expect(controller.unreadCount, 0);
  });

  test(
    'Hub seen state preserves the legacy value and isolates two accounts',
    () async {
      SharedPreferences.setMockInitialValues({
        'geolock.hub.notifications_seen.hub': time,
      });
      final activity = [
        HubActivity.fromRow({'occurred_at': recent, 'event_key': 'item'}),
      ];
      Future<int> unread(String owner) => HubNotificationStore.unreadCount(
        'hub',
        activity,
        owner: owner,
        isCurrent: () => true,
      );
      expect(
        await HubNotificationStore.lastSeen(
          'hub',
          owner: 'first',
          isCurrent: () => true,
        ),
        DateTime.parse(time),
      );
      await HubNotificationStore.markSeen(
        'hub',
        DateTime.parse(recent),
        owner: 'first',
        isCurrent: () => true,
      );
      expect(await unread('first'), 0);
      expect(
        await HubNotificationStore.lastSeen(
          'hub',
          owner: 'second',
          isCurrent: () => true,
        ),
        isNull,
      );
      expect(await unread('second'), 1);
    },
  );
}
