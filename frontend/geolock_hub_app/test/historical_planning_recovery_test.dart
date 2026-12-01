import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

const owner = 'ngo';
const activeKey = 'ngo_planning_request_ngo';
const otherKey = 'ngo_planning_request_other';
const request = '00000000-0000-4000-8000-000000000001';
const snapshot = '00000000-0000-4000-8000-000000000002';
const otherId = '00000000-0000-4000-8000-000000000003';
const historyKey = 'ngo_planning_history_ngo_$request';
const saved = <String, dynamic>{
  'request_id': request,
  'snapshot_id': snapshot,
  'status': 'pending',
  'failure_code': 'PLANNER_CONNECTION_FAILED',
};
const unrelated = {'request_id': otherId, 'status': 'pending'};
const recoveryRpc = 'get_my_historical_planning_recovery';

Map<String, dynamic> evidence([String result = 'EXPIRED_NO_COMMIT']) => {
  'contract': 'geolock.historical-planning-recovery.v1',
  'ngo_id': owner,
  'request_id': request,
  'snapshot_id': snapshot,
  'outcome': result,
  'checked_at': '2026-12-01T15:00:00Z',
  'horizon_end': '2026-12-01T14:00:00Z',
  'candidate_ids': [],
  'attested_candidate_ids': [],
  'route_ids': [],
  'receipt_request_ids': [],
};

NgoRoutingRepository repository(Future<Object?> Function() response) =>
    NgoRoutingRepository(
      identity: () => owner,
      rpc: (name, params) async {
        expect(name, recoveryRpc);
        expect(params, {'p_request': request, 'p_snapshot': snapshot});
        return response();
      },
      planner: (_) async => fail('Retirement must not send planning'),
    );

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      activeKey: jsonEncode(saved),
      otherKey: jsonEncode(unrelated),
    });
  });

  for (final result in [
    evidence('UNCONFIRMED'),
    evidence('CANDIDATE_EXISTS'),
    evidence('COMMITTED_ROUTE'),
    {...evidence(), 'ngo_id': 'other'},
    {...evidence(), 'snapshot_id': otherId},
    {
      ...evidence(),
      'receipt_request_ids': [otherId],
    },
    {...evidence(), 'checked_at': '2026-12-01T13:00:00Z'},
  ]) {
    test('unsafe evidence retains saved request: $result', () async {
      final repo = repository(() async => result);
      await expectLater(
        repo.retireHistoricalPlanning(owner: owner, expected: saved),
        throwsA(anyOf(isA<StateError>(), isA<FormatException>())),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(await repo.pendingPlanning(), saved);
      expect(prefs.getString(historyKey), isNull);
      expect(prefs.getString(otherKey), jsonEncode(unrelated));
    });
  }

  test('concurrent and repeated retirement archives once', () async {
    var reads = 0;
    final response = Completer<Object?>();
    final repo = repository(() {
      reads++;
      return response.future;
    });
    final retirement = repo.retireHistoricalPlanning(
      owner: owner,
      expected: saved,
    );
    await expectLater(
      repo.retireHistoricalPlanning(owner: owner, expected: saved),
      throwsStateError,
    );
    response.complete(evidence());
    await retirement;
    await expectLater(
      repo.retireHistoricalPlanning(owner: owner, expected: saved),
      throwsStateError,
    );
    final prefs = await SharedPreferences.getInstance();
    expect(reads, 1);
    expect(await repo.pendingPlanning(), isEmpty);
    expect(jsonDecode(prefs.getString(historyKey)!), {
      'original_request': saved,
      'terminal_response': evidence(),
    });
    expect(prefs.getString(otherKey), jsonEncode(unrelated));
  });

  test('an entry replaced during the status read is preserved', () async {
    final prefs = await SharedPreferences.getInstance();
    final replacement = {...saved, 'request_id': otherId};
    final repo = repository(() async {
      await prefs.setString(activeKey, jsonEncode(replacement));
      return evidence();
    });
    await expectLater(
      repo.retireHistoricalPlanning(owner: owner, expected: saved),
      throwsStateError,
    );
    expect(await repo.pendingPlanning(), replacement);
    expect(prefs.getString(historyKey), isNull);
    expect(prefs.getString(otherKey), jsonEncode(unrelated));
  });

  test('a separate saved authorization operation blocks retirement', () async {
    final prefs = await SharedPreferences.getInstance();
    const operationKey = 'ngo_route_operation_ngo';
    final operation = jsonEncode(unrelated);
    await prefs.setString(operationKey, operation);
    final repo = repository(() async => evidence());
    await expectLater(
      repo.retireHistoricalPlanning(owner: owner, expected: saved),
      throwsStateError,
    );
    expect(prefs.getString(operationKey), operation);
    expect(await repo.pendingPlanning(), saved);
    expect(prefs.getString(historyKey), isNull);
  });

  testWidgets('explicit confirmation rechecks, retires and refreshes routes', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(375, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var checks = 0;
    var overviewReads = 0;
    var currentOutcome = 'EXPIRED_NO_COMMIT';
    final repo = NgoRoutingRepository(
      identity: () => owner,
      planner: (_) async => fail('Must not generate a route'),
      rpc: (name, _) async {
        switch (name) {
          case recoveryRpc:
            checks++;
            return evidence(currentOutcome);
          case 'list_my_vehicles':
            return {'vehicles': []};
          case 'get_my_claim_cards_v2':
            return [];
          case 'get_my_routing_overview':
            overviewReads++;
            return {
              'contract': 'geolock.ngo-routing.v1',
              'ngo_id': owner,
              'policy_id': 'policy',
              'authorization_enforced': true,
              'eligible_tasks': [],
              'routes': [],
            };
          default:
            return fail('Unexpected RPC $name');
        }
      },
    );
    await tester.pumpWidget(MaterialApp(home: NgoRoutesPage(repository: repo)));
    await tester.pumpAndSettle();
    expect(find.text('Route request pending'), findsOneWidget);
    await tester.tap(find.byTooltip('Route support'));
    await tester.pumpAndSettle();
    final check = find.text('Check historical outcome (read only)');
    final retire = find.text('Retire this planning request');
    Future<void> tap(Finder button) async {
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
    }

    expect(retire, findsNothing);
    await tap(check);
    expect(checks, 1);
    await tap(retire);
    await tap(find.text('Keep request'));
    expect(checks, 1);
    expect(await repo.pendingPlanning(), saved);
    await tap(retire);
    currentOutcome = 'UNCONFIRMED';
    await tap(find.text('Confirm retirement'));
    expect(checks, 2);
    expect(retire, findsNothing);
    expect(await repo.pendingPlanning(), saved);
    currentOutcome = 'EXPIRED_NO_COMMIT';
    await tap(check);
    await tap(retire);
    await tap(find.text('Confirm retirement'));
    expect(checks, 4);
    expect(overviewReads, 2);
    expect(find.text('Route request pending'), findsNothing);
    expect(await repo.pendingPlanning(), isEmpty);
  });
}
