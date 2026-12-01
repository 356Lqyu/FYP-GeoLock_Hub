// Synthetic persistence/RPCs only; no Supabase calls or planning writes.
import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/routing_worker_client.dart';

const currentMethods = ['fcfs', 'nearest_neighbour', 'proposed'];
const legacyMethods = [
  'fcfs',
  'nearest_neighbour',
  'distance_only',
  'proposed',
];

Map<String, dynamic> result([List<String?> methods = currentMethods]) => {
  'ngo_id': 'owner',
  'kind': 'ADVISORY_CANDIDATE',
  'dispatch_authority_issued': false,
  'snapshot_id': 'snapshot',
  'outcome': 'INFEASIBLE',
  'validation_status': 'LOCAL_ONLY',
  'methods': [
    for (final name in methods)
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

void main() {
  test(
    'failed phone health check creates no snapshot and no pending write context',
    () async {
      var rpcCalls = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'owner',
        rpc: (name, p) async {
          rpcCalls++;
          return {};
        },
        planner: (_) async => result(),
        plannerReady: () async => throw RoutingRequestFailure(
          'Synthetic disconnected phone',
          code: 'PLANNER_HEALTH_CONNECTION_FAILED',
          phase: 'planner_health',
        ),
      );
      await expectLater(repo.plan(['v'], 'r', 'policy'), throwsStateError);
      expect(rpcCalls, 0);
      expect(await repo.pendingPlanning(), isEmpty);
    },
  );
  setUp(() => SharedPreferences.setMockInitialValues({}));

  NgoRoutingRepository comparisonRepository(List<String?> methods) =>
      NgoRoutingRepository(
        identity: () => 'owner',
        rpc: (_, _) async => {'ngo_id': 'owner', 'snapshot_id': 'snapshot'},
        planner: (_) async => result(methods),
      );

  for (final methods in [currentMethods, legacyMethods]) {
    test('accepts exact ${methods.length}-method advisory result', () async {
      final repo = comparisonRepository(methods);
      expect(await repo.plan(['v'], 'request', 'policy'), result(methods));
    });
  }

  const invalidMethodSets = <String, List<String?>>{
    'missing proposed': ['fcfs', 'nearest_neighbour'],
    'duplicate': ['fcfs', 'fcfs', 'proposed'],
    'unexpected': ['fcfs', 'nearest_neighbour', 'unexpected'],
    'null': ['fcfs', 'nearest_neighbour', null],
    'legacy duplicate': ['fcfs', 'nearest_neighbour', 'proposed', 'proposed'],
    'legacy with extra method': [...legacyMethods, 'unexpected'],
  };
  for (final entry in invalidMethodSets.entries) {
    test('rejects advisory methods with ${entry.key}', () async {
      final repo = comparisonRepository(entry.value);
      await expectLater(
        repo.plan(['v'], 'request', 'policy'),
        throwsA(isA<FormatException>()),
      );
      expect((await repo.pendingPlanning())['status'], 'pending');
      expect(
        (await repo.pendingPlanning())['failure_code'],
        'PLANNER_RESPONSE_INVALID',
      );
    });
  }
  test(
    'HTTP unknown survives repository recreation and reuses snapshot without another begin RPC',
    () async {
      var begins = 0;
      var attempts = 0;
      final requests = <String>[];
      NgoRoutingRepository repository() => NgoRoutingRepository(
        identity: () => 'owner',
        rpc: (name, params) async {
          expect(name, 'begin_my_routing_snapshot');
          begins++;
          expect(params['p_request'], 'original-request');
          return {'ngo_id': 'owner', 'snapshot_id': 'snapshot'};
        },
        planner: (body) async {
          attempts++;
          requests.add(body['request_id'] as String);
          expect(body['snapshot_id'], 'snapshot');
          if (attempts == 1) {
            throw RoutingRequestFailure(
              'Synthetic timeout',
              code: 'PLANNER_TIMEOUT',
              phase: 'planner_http',
              outcomeUnknown: true,
            );
          }
          return result();
        },
      );
      var repo = repository();
      await expectLater(
        repo.plan(['v'], 'original-request', 'policy'),
        throwsStateError,
      );
      expect((await repo.pendingPlanning())['status'], 'pending');
      await expectLater(repo.clearFinishedPlanning(), throwsStateError);
      repo = repository();
      final response = await repo.plan(
        ['v'],
        'new-ui-request-must-not-be-used',
        'policy',
      );
      expect(response['outcome'], 'INFEASIBLE');
      expect(begins, 1);
      expect(requests, ['original-request', 'original-request']);
      expect((await repo.pendingPlanning())['status'], 'infeasible');
      await repo.clearFinishedPlanning();
      expect(await repo.pendingPlanning(), isEmpty);
    },
  );
  test(
    'unknown snapshot response preserves the original idempotency key',
    () async {
      final ids = <String>[];
      final repo = NgoRoutingRepository(
        identity: () => 'owner',
        rpc: (name, p) async {
          ids.add(p['p_request'] as String);
          if (ids.length == 1) throw TimeoutException('SYNTHETIC');
          return {'ngo_id': 'owner', 'snapshot_id': 'snapshot'};
        },
        planner: (_) async => result(),
      );
      await expectLater(
        repo.plan(['v'], 'first', 'policy'),
        throwsA(
          isA<RoutingRequestFailure>().having(
            (e) => e.phase,
            'phase',
            'begin_my_routing_snapshot',
          ),
        ),
      );
      await repo.plan(['v'], 'second', 'policy');
      expect(ids, ['first', 'first']);
    },
  );
  test(
    'changing policy or vehicles never silently replaces a pending request',
    () async {
      var calls = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'owner',
        rpc: (name, p) async {
          calls++;
          throw TimeoutException('SYNTHETIC');
        },
        planner: (_) async => result(),
      );
      await expectLater(repo.plan(['v'], 'first', 'policy'), throwsStateError);
      await expectLater(
        repo.plan(['other-v'], 'second', 'policy'),
        throwsStateError,
      );
      await expectLater(
        repo.plan(['v'], 'third', 'different-policy'),
        throwsStateError,
      );
      expect(calls, 1);
      expect((await repo.pendingPlanning())['request_id'], 'first');
    },
  );

  const request = '00000000-0000-4000-8000-000000000001';
  const snapshot = '00000000-0000-4000-8000-000000000002';
  const nextRequest = '00000000-0000-4000-8000-000000000003';
  const activeKey = 'ngo_planning_request_owner';
  const saved = <String, dynamic>{
    'request_id': request,
    'snapshot_id': snapshot,
    'status': 'rejected',
    'policy_id': 'policy',
    'vehicle_ids': ['v'],
    'failure_code': 'PLANNER_HTTP_REJECTED',
  };

  test(
    'rejected legacy IDs support read-only recovery and stay guarded',
    () async {
      SharedPreferences.setMockInitialValues({activeKey: jsonEncode(saved)});
      final reads = <String>[];
      final repo = NgoRoutingRepository(
        identity: () => 'owner',
        rpc: (name, _) async => fail('Unexpected RPC: $name'),
        planner: (_) async => fail('Must neither generate nor replay'),
        savedPlanner: (body) async {
          reads.add(body['request_id'] as String);
          expect(body['snapshot_id'], snapshot);
          return {
            ...result(),
            'snapshot_id': snapshot,
            'saved_result_display_only': true,
          };
        },
      );
      expect(NgoRoutingRepository.canCheckHistoricalPlanning(saved), true);
      final read = await repo.readSavedPlanning(expected: saved);
      expect(read['outcome'], 'INFEASIBLE');
      await expectLater(repo.clearFinishedPlanning(), throwsStateError);
      await expectLater(
        repo.generateRoute(['v'], nextRequest, 'policy'),
        throwsStateError,
      );
      expect(await repo.pendingPlanning(), saved);
      expect(reads, [request]);
    },
  );

  for (final (changes, diagnostic) in [
    (<String, dynamic>{'request_id': 43}, 'request ID is missing or invalid'),
    (<String, dynamic>{'snapshot_id': null}, 'No snapshot ID was confirmed'),
    (<String, dynamic>{'snapshot_id': ''}, 'snapshot ID is invalid'),
    (<String, dynamic>{'status': 7}, 'unsupported status'),
  ]) {
    test('reports $diagnostic without a network call', () async {
      final entry = {...saved, ...changes};
      SharedPreferences.setMockInitialValues({activeKey: jsonEncode(entry)});
      final repo = NgoRoutingRepository(
        identity: () => 'owner',
        rpc: (name, _) async => fail('Unexpected RPC: $name'),
        savedPlanner: (_) async => fail('Must not read malformed IDs'),
      );
      await expectLater(
        repo.readSavedPlanning(expected: entry),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains(diagnostic),
          ),
        ),
      );
      expect(await repo.pendingPlanning(), entry);
    });
  }

  test(
    'empty snapshot creation response preserves original request and phase',
    () async {
      final repo = NgoRoutingRepository(
        identity: () => 'owner',
        rpc: (name, _) async {
          expect(name, 'begin_my_routing_snapshot');
          return {'ngo_id': 'owner', 'snapshot_id': ''};
        },
        planner: (_) async => fail('No snapshot was confirmed'),
      );
      await expectLater(
        repo.generateRoute(['v'], request, 'policy'),
        throwsStateError,
      );
      final pending = await repo.pendingPlanning();
      expect(pending['request_id'], request);
      expect(pending['snapshot_id'], isNull);
      expect(pending['status'], 'pending');
      expect(pending['phase'], 'begin_my_routing_snapshot');
    },
  );

  test(
    'planner connection failure after snapshot preserves evidence and blocks another send',
    () async {
      var plannerCalls = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'owner',
        rpc: (name, _) async {
          expect(name, 'begin_my_routing_snapshot');
          return {'ngo_id': 'owner', 'snapshot_id': snapshot};
        },
        planner: (_) async {
          plannerCalls++;
          throw RoutingRequestFailure(
            'Synthetic connection failure',
            code: 'PLANNER_CONNECTION_FAILED',
            phase: 'planner_http',
            transportReason: 'CONNECTION_REFUSED',
            outcomeUnknown: true,
          );
        },
      );
      await expectLater(
        repo.generateRoute(['v'], request, 'policy'),
        throwsStateError,
      );
      await expectLater(
        repo.generateRoute(['v'], nextRequest, 'policy'),
        throwsStateError,
      );
      final pending = await repo.pendingPlanning();
      expect(pending['request_id'], request);
      expect(pending['snapshot_id'], snapshot);
      expect(pending['failure_code'], 'PLANNER_CONNECTION_FAILED');
      expect(pending['phase'], 'planner_http');
      expect(pending['failure_transport_reason'], 'CONNECTION_REFUSED');
      expect(plannerCalls, 1);
    },
  );

  test('only explicit new generation follows verified retirement', () async {
    SharedPreferences.setMockInitialValues({activeKey: jsonEncode(saved)});
    final sent = <String>[];
    final repo = NgoRoutingRepository(
      identity: () => 'owner',
      rpc: (name, args) async {
        if (name == 'get_my_historical_planning_recovery') {
          expect(args, {'p_request': request, 'p_snapshot': snapshot});
          return {
            'contract': 'geolock.historical-planning-recovery.v1',
            'ngo_id': 'owner',
            'request_id': request,
            'snapshot_id': snapshot,
            'outcome': 'EXPIRED_NO_COMMIT',
            'checked_at': '2026-12-01T09:00:00Z',
            'horizon_end': '2026-12-01T08:00:00Z',
            'candidate_ids': [],
            'attested_candidate_ids': [],
            'route_ids': [],
            'receipt_request_ids': [],
          };
        }
        expect(name, 'begin_my_routing_snapshot');
        expect(args['p_request'], nextRequest);
        return {'ngo_id': 'owner', 'snapshot_id': 'snapshot'};
      },
      planner: (body) async {
        sent.add(body['request_id'] as String);
        return result();
      },
    );
    await repo.retireHistoricalPlanning(owner: 'owner', expected: saved);
    expect(sent, isEmpty);
    await repo.generateRoute(['v'], nextRequest, 'policy');
    expect(sent, [nextRequest]);
    final prefs = await SharedPreferences.getInstance();
    expect(
      jsonDecode(
        prefs.getString('ngo_planning_history_owner_$request')!,
      )['original_request'],
      saved,
    );
  });

  test(
    'definite HTTP 422 is recorded and keeps the sealed attempt guarded',
    () async {
      const diagnostic = {
        'category': 'ROUTING_CONTRACT',
        'validation_stage': 'prepare_planning_input',
        'validation_code': 'INVALID_ROUTE_HORIZON',
        'field': 'vehicle.max_route_duration_min',
      };
      var sends = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'owner',
        rpc: (name, _) async {
          expect(name, 'begin_my_routing_snapshot');
          return {'ngo_id': 'owner', 'snapshot_id': snapshot};
        },
        planner: (_) async {
          sends++;
          throw RoutingRequestFailure(
            'Synthetic rejection',
            code: 'ROUTING_INPUT_OR_OUTPUT_INVALID',
            phase: 'planner_http',
            httpStatus: 422,
            contractDiagnostic: diagnostic,
          );
        },
      );
      await expectLater(
        repo.generateRoute(['v'], request, 'policy'),
        throwsStateError,
      );
      final pending = await repo.pendingPlanning();
      expect(pending['status'], 'rejected');
      expect(pending['failure_http_status'], 422);
      expect(pending['failure_diagnostic'], diagnostic);
      await expectLater(
        repo.generateRoute(['v'], nextRequest, 'policy'),
        throwsStateError,
      );
      expect(sends, 1);
    },
  );
}
