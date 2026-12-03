// Phase 3: EXPIRED_UNATTESTED and unsealed EXPIRED_NO_COMMIT recovery.
// Synthetic RPC responses and in-memory preferences only; no Supabase calls.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/routing_diagnostics_page.dart';
import 'package:geolock_hub_app/routing/routing_worker_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

const owner = 'ngo';
const activeKey = 'ngo_planning_request_ngo';
const request = '00000000-0000-4000-8000-000000000001';
const snapshot = '00000000-0000-4000-8000-000000000002';
const candidate = '00000000-0000-4000-8000-000000000003';
const newRequest = '00000000-0000-4000-8000-000000000004';
const newSnapshot = '00000000-0000-4000-8000-000000000005';
const newCandidate = '00000000-0000-4000-8000-000000000006';
const historyKey = 'ngo_planning_history_ngo_$request';
const recoveryRpc = 'get_my_historical_planning_recovery';

/// Phase 2 left this record: the worker's validator could not reach its
/// database, then the retry came back SNAPSHOT_STALE.
const staleValidatorRecord = <String, dynamic>{
  'request_id': request,
  'snapshot_id': snapshot,
  'policy_id': 'policy',
  'vehicle_ids': ['vehicle'],
  'status': 'rejected',
  'failure_code': 'SNAPSHOT_STALE',
  'phase': 'planner_http',
  'failure_http_status': 409,
};

Map<String, dynamic> evidence(
  String outcome, {
  List<Object?> candidates = const [candidate],
  String checkedAt = '2026-12-02T15:00:00Z',
  String horizonEnd = '2026-12-02T14:00:00Z',
  List<Object?> attested = const [],
  List<Object?> routes = const [],
  List<Object?> receipts = const [],
}) => {
  'contract': 'geolock.historical-planning-recovery.v1',
  'ngo_id': owner,
  'request_id': request,
  'snapshot_id': snapshot,
  'outcome': outcome,
  'checked_at': checkedAt,
  'horizon_end': horizonEnd,
  'candidate_ids': candidates,
  'attested_candidate_ids': attested,
  'route_ids': routes,
  'receipt_request_ids': receipts,
};

Map<String, dynamic> advisory() => {
  'ngo_id': owner,
  'kind': 'ADVISORY_CANDIDATE',
  'dispatch_authority_issued': false,
  'snapshot_id': newSnapshot,
  'outcome': 'FEASIBLE',
  'validation_status': 'ATTESTED',
  'candidate_id': newCandidate,
  'methods': [
    for (final name in ['fcfs', 'nearest_neighbour', 'proposed'])
      {
        'method': name,
        'plan': {
          'method': name,
          'dispatch_authority_issued': false,
          'routes': [],
        },
        'validation': {'metrics': {}},
      },
  ],
};

class Backend {
  Map<String, dynamic> Function() recovery = () =>
      evidence('EXPIRED_UNATTESTED');
  int recoveryReads = 0;
  final begins = <String>[];
  final planned = <Map<String, dynamic>>[];

  NgoRoutingRepository repository() => NgoRoutingRepository(
    identity: () => owner,
    rpc: (name, params) async {
      switch (name) {
        case recoveryRpc:
          recoveryReads++;
          expect(params, {'p_request': request, 'p_snapshot': snapshot});
          return recovery();
        case 'begin_my_routing_snapshot':
          begins.add(params['p_request'] as String);
          return {'ngo_id': owner, 'snapshot_id': newSnapshot};
        case 'get_my_route_candidate_status':
          return {
            'ngo_id': owner,
            'contract': NgoRoutingRepository.candidateStatusContract,
            'candidate_id': newCandidate,
            'valid_until': '2026-12-02T16:00:00Z',
            'server_now': '2026-12-02T15:00:00Z',
          };
        default:
          return fail('Unexpected RPC $name');
      }
    },
    planner: (body) async {
      planned.add(Map.of(body));
      return advisory();
    },
  );
}

Future<Map<String, dynamic>> saved() async {
  final prefs = await SharedPreferences.getInstance();
  final text = prefs.getString(activeKey);
  return text == null ? {} : routingObject(jsonDecode(text));
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      activeKey: jsonEncode(staleValidatorRecord),
    });
  });

  test('EXPIRED_UNATTESTED is a terminal outcome; others are not', () {
    expect(NgoRoutingRepository.terminalHistoricalOutcomes, {
      'EXPIRED_NO_COMMIT',
      'EXPIRED_UNATTESTED',
    });
  });

  test('stale saved requests can be checked but not resent', () {
    expect(
      NgoRoutingRepository.canCheckHistoricalPlanning(staleValidatorRecord),
      isTrue,
    );
    expect(
      NgoRoutingRepository.canRetrySavedPlanning(staleValidatorRecord),
      isFalse,
    );
    expect(
      NgoRoutingRepository.needsPlanningReconciliation(staleValidatorRecord),
      isTrue,
    );
  });

  test(
    'proven EXPIRED_UNATTESTED retires, archives evidence and allows a new route',
    () async {
      final backend = Backend();
      final repo = backend.repository();
      await expectLater(
        repo.generateRoute(['vehicle'], newRequest, 'policy'),
        throwsStateError,
        reason: 'blocked until retired',
      );
      expect(backend.begins, isEmpty);
      await repo.retireHistoricalPlanning(
        owner: owner,
        expected: staleValidatorRecord,
      );
      expect(await saved(), isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString(historyKey)!), {
        'original_request': staleValidatorRecord,
        'terminal_response': evidence('EXPIRED_UNATTESTED'),
      });
      // Repeated retirement finds nothing to retire and sends nothing.
      await expectLater(
        repo.retireHistoricalPlanning(
          owner: owner,
          expected: staleValidatorRecord,
        ),
        throwsStateError,
      );
      expect(backend.recoveryReads, 1);
      final result = await repo.generateRoute(
        ['vehicle'],
        newRequest,
        'policy',
      );
      expect(result['candidate_id'], newCandidate);
      expect(backend.begins, [newRequest]);
      expect(backend.planned, [
        {'request_id': newRequest, 'snapshot_id': newSnapshot},
      ]);
      expect((await saved())['status'], 'candidate_ready');
    },
  );

  test(
    'expired unsealed planner request retires with EXPIRED_NO_COMMIT',
    () async {
      final backend = Backend()
        ..recovery = () => evidence('EXPIRED_NO_COMMIT', candidates: []);
      SharedPreferences.setMockInitialValues({
        activeKey: jsonEncode({
          ...staleValidatorRecord,
          'status': 'not_processed',
          'failure_code': 'PLANNER_DATABASE_UNAVAILABLE',
        }),
      });
      await backend.repository().retireHistoricalPlanning(
        owner: owner,
        expected: {
          ...staleValidatorRecord,
          'status': 'not_processed',
          'failure_code': 'PLANNER_DATABASE_UNAVAILABLE',
        },
      );
      expect(await saved(), isEmpty);
    },
  );

  final unsafe = <String, Map<String, dynamic>>{
    'unconfirmed': evidence('UNCONFIRMED'),
    'candidate exists': evidence('CANDIDATE_EXISTS'),
    'committed route': evidence('COMMITTED_ROUTE', routes: [newSnapshot]),
    'unknown future outcome': evidence('EXPIRED_SOMETHING_NEW'),
    'checked exactly at the horizon': evidence(
      'EXPIRED_UNATTESTED',
      checkedAt: '2026-12-02T14:00:00Z',
    ),
    'checked before the horizon': evidence(
      'EXPIRED_UNATTESTED',
      checkedAt: '2026-12-02T13:59:59Z',
    ),
    'non-UTC server time': evidence(
      'EXPIRED_UNATTESTED',
      checkedAt: '2026-12-02T15:00:00',
    ),
    'missing horizon': {...evidence('EXPIRED_UNATTESTED'), 'horizon_end': null},
    'no candidate listed': evidence('EXPIRED_UNATTESTED', candidates: []),
    'invalid candidate id': evidence(
      'EXPIRED_UNATTESTED',
      candidates: ['not-a-uuid'],
    ),
    'attested candidate': evidence('EXPIRED_UNATTESTED', attested: [candidate]),
    'route evidence': evidence('EXPIRED_UNATTESTED', routes: [newSnapshot]),
    'receipt evidence': evidence('EXPIRED_UNATTESTED', receipts: [newRequest]),
    'missing receipt list': {
      ...evidence('EXPIRED_UNATTESTED'),
      'receipt_request_ids': null,
    },
    'no-commit with a candidate': evidence('EXPIRED_NO_COMMIT'),
    'another NGO': {...evidence('EXPIRED_UNATTESTED'), 'ngo_id': 'other'},
    'another snapshot': {
      ...evidence('EXPIRED_UNATTESTED'),
      'snapshot_id': newSnapshot,
    },
  };
  for (final entry in unsafe.entries) {
    test('unsafe evidence keeps the saved request: ${entry.key}', () async {
      final backend = Backend()..recovery = () => entry.value;
      final repo = backend.repository();
      await expectLater(
        repo.retireHistoricalPlanning(
          owner: owner,
          expected: staleValidatorRecord,
        ),
        throwsA(anyOf(isA<StateError>(), isA<FormatException>())),
      );
      expect(await saved(), staleValidatorRecord);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(historyKey), isNull);
      await expectLater(
        repo.generateRoute(['vehicle'], newRequest, 'policy'),
        throwsStateError,
      );
      expect(backend.begins, isEmpty);
    });
  }

  test(
    'the device clock is never used: only the server evidence decides',
    () async {
      // Server times far from the device clock are judged against each other.
      final backend = Backend()
        ..recovery = () => evidence(
          'EXPIRED_UNATTESTED',
          checkedAt: '2099-01-01T00:00:01Z',
          horizonEnd: '2099-01-01T00:00:00Z',
        );
      await backend.repository().retireHistoricalPlanning(
        owner: owner,
        expected: staleValidatorRecord,
      );
      expect(await saved(), isEmpty);
      SharedPreferences.setMockInitialValues({
        activeKey: jsonEncode(staleValidatorRecord),
      });
      final unproven = Backend()
        ..recovery = () => evidence(
          'UNCONFIRMED',
          checkedAt: '2099-01-01T00:00:00Z',
          horizonEnd: '2000-01-01T00:00:00Z',
        );
      await expectLater(
        unproven.repository().retireHistoricalPlanning(
          owner: owner,
          expected: staleValidatorRecord,
        ),
        throwsStateError,
      );
      expect(await saved(), staleValidatorRecord);
    },
  );

  test(
    'a late attestation between the check and retirement keeps the request',
    () async {
      final backend = Backend();
      final repo = backend.repository();
      final checked = await repo.checkHistoricalPlanning(
        owner: owner,
        expected: staleValidatorRecord,
      );
      expect(checked['outcome'], 'EXPIRED_UNATTESTED');
      // The validator attested after the check: the fresh re-check sees it.
      backend.recovery = () => evidence('CANDIDATE_EXISTS');
      await expectLater(
        repo.retireHistoricalPlanning(
          owner: owner,
          expected: staleValidatorRecord,
        ),
        throwsStateError,
      );
      expect(backend.recoveryReads, 2);
      expect(await saved(), staleValidatorRecord);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(historyKey), isNull);
    },
  );

  testWidgets('routes page explains an expired saved request', (tester) async {
    await tester.binding.setSurfaceSize(const Size(375, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final repo = NgoRoutingRepository(
      identity: () => owner,
      planner: (_) async => fail('Must not plan'),
      rpc: (name, _) async => switch (name) {
        'list_my_vehicles' => {'vehicles': []},
        'get_my_claim_cards_v2' => [],
        'get_my_routing_overview' => {
          'contract': 'geolock.ngo-routing.v1',
          'ngo_id': owner,
          'policy_id': 'policy',
          'authorization_enforced': true,
          'eligible_tasks': [],
          'routes': [],
        },
        _ => fail('Unexpected RPC $name'),
      },
    );
    await tester.pumpWidget(MaterialApp(home: NgoRoutesPage(repository: repo)));
    await tester.pumpAndSettle();
    expect(find.text('Saved route request expired'), findsOneWidget);
    expect(find.byKey(const Key('route-retry-saved')), findsNothing);
    expect(find.text('Route request pending'), findsNothing);
  });

  testWidgets(
    'Route Support retires EXPIRED_UNATTESTED only after a fresh server check',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(375, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var checks = 0;
      final repo = NgoRoutingRepository(
        identity: () => owner,
        planner: (_) async => fail('Retirement must not plan'),
        rpc: (name, _) async {
          switch (name) {
            case recoveryRpc:
              checks++;
              return evidence('EXPIRED_UNATTESTED');
            case 'list_my_vehicles':
              return {'vehicles': []};
            case 'get_my_claim_cards_v2':
              return [];
            case 'get_my_routing_overview':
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
      await tester.pumpWidget(
        MaterialApp(home: NgoRoutesPage(repository: repo)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Route support'));
      await tester.pumpAndSettle();
      // Route Support is a lazily built ListView: a button below the viewport
      // and cache extent is not in the tree until the user scrolls to it.
      final supportList = find
          .descendant(
            of: find.byType(RoutingDiagnosticsPage),
            matching: find.byType(Scrollable),
          )
          .first;
      Future<void> tap(Finder button) async {
        if (button.evaluate().isEmpty) {
          await tester.scrollUntilVisible(button, 120, scrollable: supportList);
        }
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      final retire = find.text('Close old request');
      expect(retire, findsNothing);
      await tap(find.text('Check request status'));
      expect(checks, 1);
      expect(find.textContaining('can no longer be started'), findsOneWidget);
      // Retire is offered only after the server proved a terminal outcome.
      await tester.scrollUntilVisible(retire, 120, scrollable: supportList);
      expect(retire, findsOneWidget);
      await tap(retire);
      await tap(find.text('Close request'));
      expect(checks, 2, reason: 'retirement re-reads the server evidence');
      expect(await repo.pendingPlanning(), isEmpty);
      expect(find.text('Saved route request expired'), findsNothing);
    },
  );

  test('routing client still classifies database outages as definite', () {
    expect(databaseUnavailableCodes, {
      'PLANNER_DATABASE_UNAVAILABLE',
      'VALIDATOR_DATABASE_UNAVAILABLE',
    });
  });
}
