import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/notifications/notification_feed.dart';
import 'package:geolock_hub_app/notifications/notification_history.dart';
import 'package:geolock_hub_app/notifications/notification_page.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const owned = '00000000-0000-4000-8000-000000000001';
const time = '2026-11-30T16:00:00.123456Z';

Map<String, Object?> row(String key, {String? target, String? id = owned}) => {
  'event_id': key,
  'event_type': 'HANDOVER_STATEMENT_RECEIVED',
  'occurred_at': time,
  'title': 'Event $key',
  'message': 'A handover statement was received.',
  'needs_action': false,
  'target_type': target,
  'target_id': id,
};

void main() {
  test(
    'history sends an exact keyset cursor and drops wrong-role targets',
    () async {
      final calls = <Map<String, dynamic>>[];
      final history = NotificationHistory(
        scope: NotificationScope.ngo,
        isCurrent: () => true,
        legacy: () async => throw StateError('Unexpected legacy read'),
        rpc: (name, params) async {
          expect(name, 'get_my_notification_feed');
          calls.add(params);
          return calls.length == 1
              ? [
                  row('a', target: 'route'),
                  row('b', target: 'ngoReconciliation', id: 'bad-id'),
                  row('c', target: 'donation'),
                ]
              : [row('c', target: 'donation')];
        },
      );
      final first = await history.load(pageSize: 2);
      expect(first.items.map((item) => item.key), ['a', 'b']);
      expect(
        first.items.first.target?.destination,
        NotificationDestination.route,
      );
      expect(first.items.last.target, isNull);
      final second = await history.load(pageSize: 2, after: first.next);
      expect(second.items.single.target, isNull);
      expect(second.next, isNull);
      expect(calls.first, {
        'p_role': 'NGO',
        'p_hub': null,
        'p_limit': 3,
        'p_before_at': null,
        'p_before_id': null,
      });
      expect(calls.last['p_before_id'], 'b');
      expect(calls.last['p_before_at'], time);
    },
  );

  test(
    'Hub passes its scope and preserves the legacy event key and target',
    () async {
      final history = NotificationHistory(
        scope: NotificationScope.hub,
        hubId: owned,
        isCurrent: () => true,
        legacy: () async => throw StateError('Unexpected legacy read'),
        rpc: (_, params) async {
          expect(params['p_role'], 'HUB_ADMIN');
          expect(params['p_hub'], owned);
          return [
            {
              ...row('BOOKED:$owned', target: 'hubDonation'),
              'event_type': 'DROP_OFF_BOOKED',
              'needs_action': true,
            },
            row('missing', target: 'hubBatch', id: null),
          ];
        },
      );
      final batch = await history.load();
      expect(batch.items.first.key, 'BOOKED:$owned');
      expect(batch.items.first.needsAction, isTrue);
      expect(
        batch.items.first.target?.destination,
        NotificationDestination.hubDonation,
      );
      expect(batch.items.last.target, isNull);
    },
  );

  test('only a missing RPC falls back, and only on the first page', () async {
    var legacyCalls = 0;
    var error = const PostgrestException(
      message: 'Could not find the function public.get_my_notification_feed',
      code: 'PGRST202',
    );
    final item = NotificationEvent(
      key: 'legacy',
      type: 'DONATION_SUBMITTED',
      title: 'Legacy event',
      message: 'Committed Phase 1 record.',
      occurredAt: DateTime.parse(time),
    );
    final history = NotificationHistory(
      scope: NotificationScope.donor,
      isCurrent: () => true,
      rpc: (_, _) async => throw error,
      legacy: () async {
        legacyCalls++;
        return [item];
      },
    );
    final batch = await history.load();
    expect(batch.items, [item]);
    expect(batch.next, isNull);
    await expectLater(
      history.load(after: item),
      throwsA(isA<PostgrestException>()),
    );
    error = const PostgrestException(
      message: 'NOTIFICATION_SCOPE_FORBIDDEN',
      code: '42501',
    );
    await expectLater(history.load(), throwsA(isA<PostgrestException>()));
    expect(legacyCalls, 1);
  });

  test('an account change discards an in-flight shared response', () async {
    var current = true;
    final response = Completer<Object?>();
    final history = NotificationHistory(
      scope: NotificationScope.donor,
      isCurrent: () => current,
      legacy: () async => [],
      rpc: (_, _) => response.future,
    );
    final pending = history.load();
    current = false;
    response.complete([row('private', target: 'donation')]);
    await expectLater(pending, throwsStateError);
  });

  testWidgets('earlier pages deduplicate and refresh resets pagination', (
    tester,
  ) async {
    var calls = 0;
    final first = NotificationEvent(
      key: 'first',
      type: 'CLAIM_CONFIRMED',
      title: 'First event',
      message: 'First message',
      occurredAt: DateTime.parse(time),
      target: (destination: NotificationDestination.claim, id: owned),
    );
    final older = NotificationEvent(
      key: 'older',
      type: 'PICKUP_COLLECTED',
      title: 'Earlier event',
      message: 'Earlier message',
      occurredAt: DateTime.parse('2026-11-20T16:00:00Z'),
    );
    final changes = StreamController<void>.broadcast();
    addTearDown(changes.close);
    var current = true;
    await tester.pumpWidget(
      MaterialApp(
        home: NotificationPage(
          load: () async => throw StateError('Unexpected legacy read'),
          loadHistory: (after) async {
            calls++;
            if (after == null) return NotificationBatch([first], next: first);
            if (calls == 2) throw StateError('Temporary page failure');
            expect(after.key, first.key);
            return NotificationBatch([first, older]);
          },
          now: () => DateTime.parse(time),
          isCurrent: () => current,
          identityChanges: changes.stream,
          buildDestination: (_) =>
              const Scaffold(body: Text('Owned claim detail')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Load earlier notifications'));
    await tester.pumpAndSettle();
    expect(find.text('First event'), findsOneWidget);
    await tester.tap(find.text('Retry loading earlier notifications'));
    await tester.pumpAndSettle();
    expect(find.text('First event'), findsOneWidget);
    expect(find.text('Earlier event'), findsOneWidget);
    expect(find.text('Earlier'), findsOneWidget);
    await tester.tap(find.text('Earlier event'));
    await tester.pumpAndSettle();
    expect(find.text('Owned claim detail'), findsNothing);
    await tester.drag(find.byType(ListView), const Offset(0, 450));
    await tester.pumpAndSettle();
    expect(find.text('Earlier event'), findsNothing);
    expect(find.text('Load earlier notifications'), findsOneWidget);
    await tester.tap(find.text('First event'));
    await tester.pumpAndSettle();
    expect(find.text('Owned claim detail'), findsOneWidget);
    current = false;
    changes.add(null);
    await tester.pumpAndSettle();
    expect(find.text('Owned claim detail'), findsNothing);
    expect(find.text('Account changed.'), findsOneWidget);
  });

  testWidgets('refresh replaces a statement with the server resolution', (
    tester,
  ) async {
    const resolutionTitle = 'Handover resolved — not collected';
    const resolutionMessage =
        'The handover review for the Rice batch was resolved without collection.';
    var resolved = false;
    final cursors = <Object?>[];
    final history = NotificationHistory(
      scope: NotificationScope.hub,
      hubId: owned,
      isCurrent: () => true,
      legacy: () async => throw StateError('Unexpected legacy read'),
      rpc: (_, params) async {
        final end = {
          ...row('CLOSED:other', target: 'hubBatch'),
          'event_type': 'CLAIM_ENDED',
          'title': 'Claim ended',
          'occurred_at': '2026-11-30T15:00:00.000000Z',
        };
        final cursor = params['p_before_id'];
        cursors.add(cursor);
        if (cursor != null) return [end];
        return [
          if (resolved)
            {
              ...row('resolved:case', target: 'hubBatch'),
              'event_type': 'HANDOVER_RESOLVED',
              'title': resolutionTitle,
              'message': resolutionMessage,
            }
          else
            {
              ...row('statement:case:1', target: 'hubBatch'),
              'title': 'Handover statement received',
            },
          end,
        ];
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: NotificationPage(
          load: () async => throw StateError('Unexpected legacy read'),
          loadHistory: (after) => history.load(after: after, pageSize: 1),
          isCurrent: () => true,
          now: () => DateTime.parse(time),
          buildDestination: (target) =>
              target.destination == NotificationDestination.hubBatch
              ? const Scaffold(body: Text('Owned batch detail'))
              : null,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Handover statement received'), findsOneWidget);
    await tester.tap(find.text('Load earlier notifications'));
    await tester.pumpAndSettle();
    expect(find.text('Claim ended'), findsOneWidget);

    resolved = true;
    await tester.drag(find.byType(ListView), const Offset(0, 450));
    await tester.pumpAndSettle();
    expect(find.text(resolutionTitle), findsOneWidget);
    expect(find.text(resolutionMessage), findsOneWidget);
    expect(find.text('Handover statement received'), findsNothing);
    expect(find.text('Claim ended'), findsNothing);
    await tester.tap(find.text('Load earlier notifications'));
    await tester.pumpAndSettle();
    expect(find.text(resolutionTitle), findsOneWidget);
    expect(find.text('Handover statement received'), findsNothing);
    expect(find.text('Claim ended'), findsOneWidget);
    expect(cursors, [null, 'statement:case:1', null, 'resolved:case']);
    await tester.tap(find.text(resolutionTitle));
    await tester.pumpAndSettle();
    expect(find.text('Owned batch detail'), findsOneWidget);
  });
}
