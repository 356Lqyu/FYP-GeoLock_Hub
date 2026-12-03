// Synthetic HTTP responses, in-memory preferences and fake RPCs only.
// Never connects to Supabase, a worker or any database.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/routing_feedback.dart';
import 'package:geolock_hub_app/routing/routing_worker_client.dart';

const owner = 'ngo';
const activeKey = 'ngo_planning_request_ngo';
const request = '00000000-0000-4000-8000-000000000001';
const snapshot = '00000000-0000-4000-8000-000000000002';
const candidate = '00000000-0000-4000-8000-000000000003';
const newUiRequest = '00000000-0000-4000-8000-000000000009';

Map<String, dynamic> advisory({bool feasible = true}) => {
  'ngo_id': owner,
  'kind': 'ADVISORY_CANDIDATE',
  'dispatch_authority_issued': false,
  'snapshot_id': snapshot,
  'outcome': feasible ? 'FEASIBLE' : 'INFEASIBLE',
  'validation_status': feasible ? 'ATTESTED' : 'LOCAL_ONLY',
  if (feasible) 'candidate_id': candidate,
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

Map<String, dynamic> candidateStatus() => {
  'ngo_id': owner,
  'contract': NgoRoutingRepository.candidateStatusContract,
  'candidate_id': candidate,
  'valid_until': '2026-12-02T10:10:00Z',
  'server_now': '2026-12-02T10:00:00Z',
};

RoutingRequestFailure workerFailure(String code, {bool unknown = false}) =>
    RoutingRequestFailure(
      'Synthetic worker answer',
      code: code,
      phase: 'planner_http',
      requestId: request,
      snapshotId: snapshot,
      httpStatus: code == 'SNAPSHOT_STALE' ? 409 : 503,
      outcomeUnknown: unknown,
    );

/// Counts every backend effect so duplicates are visible.
class Backend {
  int begins = 0;
  int statusReads = 0;
  final planned = <Map<String, dynamic>>[];
  final answers = <Object>[];
  final savedDuringCall = <Object?>[];

  NgoRoutingRepository repository({Future<void> Function()? ready}) =>
      NgoRoutingRepository(
        identity: () => owner,
        plannerReady: ready,
        rpc: (name, params) async {
          switch (name) {
            case 'begin_my_routing_snapshot':
              begins++;
              expect(params['p_request'], request);
              return {'ngo_id': owner, 'snapshot_id': snapshot};
            case 'get_my_route_candidate_status':
              statusReads++;
              return candidateStatus();
            default:
              return fail('Unexpected RPC $name');
          }
        },
        planner: (body) async {
          planned.add(Map.of(body));
          final prefs = await SharedPreferences.getInstance();
          savedDuringCall.add(
            routingObject(jsonDecode(prefs.getString(activeKey)!))['status'],
          );
          final answer = answers.removeAt(0);
          if (answer is RoutingRequestFailure) throw answer;
          return answer;
        },
      );
}

Future<Map<String, dynamic>> saved() async {
  final prefs = await SharedPreferences.getInstance();
  final text = prefs.getString(activeKey);
  return text == null ? {} : routingObject(jsonDecode(text));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('worker client', () {
    RoutingWorkerClient client(int status, String code) => RoutingWorkerClient(
      baseUrl: 'http://127.0.0.1:8787',
      accessToken: () => 'synthetic-token',
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'error': {'code': code, 'retryable': true},
          }),
          status,
        ),
      ),
    );

    for (final code in databaseUnavailableCodes) {
      test(
        '$code is a definite, safe answer (not an unknown outcome)',
        () async {
          await expectLater(
            client(
              503,
              code,
            ).plan({'request_id': request, 'snapshot_id': snapshot}),
            throwsA(
              isA<RoutingRequestFailure>()
                  .having((e) => e.code, 'code', code)
                  .having((e) => e.httpStatus, 'status', 503)
                  .having((e) => e.outcomeUnknown, 'unknown', false)
                  .having((e) => e.requestId, 'request', request)
                  .having((e) => e.snapshotId, 'snapshot', snapshot),
            ),
          );
        },
      );
    }

    test(
      'genuinely uncertain worker outcome still keeps pending protection',
      () async {
        await expectLater(
          client(
            503,
            'RPC_OUTCOME_UNKNOWN_RETRY_SAME_REQUEST',
          ).plan({'request_id': request, 'snapshot_id': snapshot}),
          throwsA(
            isA<RoutingRequestFailure>().having(
              (e) => e.outcomeUnknown,
              'unknown',
              true,
            ),
          ),
        );
      },
    );

    test(
      'health reports startup database verification without a database call',
      () async {
        for (final reported in [true, false, null]) {
          final worker = RoutingWorkerClient(
            baseUrl: 'http://127.0.0.1:8787',
            accessToken: () => 'synthetic-token',
            client: MockClient((request) async {
              expect(request.url.path, '/health');
              return http.Response(
                jsonEncode({
                  'status': 'ACTIVE',
                  'project_ref': 'rcgyuwiidqvrgbxswhqj',
                  'database_verified_at_start': ?reported,
                }),
                200,
              );
            }),
          );
          await worker.checkReady();
          expect(worker.databaseVerifiedAtStart, reported);
        }
      },
    );
  });

  group('messages', () {
    test('Check connection never claims more than /health proves', () {
      expect(
        plannerConnectionMessage(true),
        contains('verified its database logins'),
      );
      for (final verified in [false, null]) {
        final text = plannerConnectionMessage(verified);
        expect(text, contains('does not confirm its database logins'));
        expect(text, isNot(contains('connection confirmed')));
      }
      expect(
        plannerConnectionMessage(true),
        contains('No snapshot or route was created'),
      );
    });

    test('validator unavailability never says there is no candidate', () {
      final (title, body) = notProcessedPlanningNotice(
        'VALIDATOR_DATABASE_UNAVAILABLE',
      );
      final failure = routingFailureMessage('VALIDATOR_DATABASE_UNAVAILABLE')!;
      for (final text in [title, body, failure]) {
        expect(text.toLowerCase(), isNot(contains('no candidate')));
        expect(text.toLowerCase(), isNot(contains('rejected')));
      }
      expect(body, contains('has not been authorised or started'));
      expect(failure, contains('has not been authorised or started'));
    });

    test('planner unavailability says the request was not completed', () {
      final (title, body) = notProcessedPlanningNotice(
        'PLANNER_DATABASE_UNAVAILABLE',
      );
      expect(title, 'Route request not completed');
      expect(body, contains('was not completed'));
      expect(body, contains('No route was authorised or started'));
      expect(
        routingFailureMessage('PLANNER_DATABASE_UNAVAILABLE'),
        contains('not completed'),
      );
    });
  });

  group('saved request retry', () {
    Future<NgoRoutingRepository> failFirst(Backend backend, String code) async {
      backend.answers.add(workerFailure(code));
      final repo = backend.repository();
      await expectLater(
        repo.generateRoute(['vehicle'], request, 'policy'),
        throwsA(
          isA<RoutingRequestFailure>().having((e) => e.code, 'code', code),
        ),
      );
      return repo;
    }

    for (final code in databaseUnavailableCodes) {
      test(
        '$code saves a retryable, still-blocking not_processed record',
        () async {
          final backend = Backend();
          final repo = await failFirst(backend, code);
          final record = await saved();
          expect(record['status'], 'not_processed');
          expect(record['request_id'], request);
          expect(record['snapshot_id'], snapshot);
          expect(record['failure_code'], code);
          expect(NgoRoutingRepository.canRetrySavedPlanning(record), isTrue);
          expect(
            NgoRoutingRepository.needsPlanningReconciliation(record),
            isTrue,
          );
          // A new snapshot is still blocked and the record cannot be discarded.
          await expectLater(
            repo.generateRoute(['vehicle'], newUiRequest, 'policy'),
            throwsStateError,
          );
          await expectLater(repo.clearFinishedPlanning(), throwsStateError);
          expect(backend.begins, 1);
          expect(backend.planned, hasLength(1));
        },
      );

      test(
        '$code: Try again reuses the same IDs and creates no duplicates',
        () async {
          final backend = Backend();
          final repo = await failFirst(backend, code);
          backend.answers.add(advisory());
          final result = await repo.retrySavedPlanning();
          expect(result['candidate_id'], candidate);
          expect(backend.begins, 1, reason: 'no second snapshot');
          expect(backend.planned, [
            {'request_id': request, 'snapshot_id': snapshot},
            {'request_id': request, 'snapshot_id': snapshot},
          ]);
          expect(
            backend.savedDuringCall.last,
            'pending',
            reason: 'an in-flight retry is protected as uncertain',
          );
          expect(backend.statusReads, 1);
          final record = await saved();
          expect(record['status'], 'candidate_ready');
          expect(record['candidate_id'], candidate);
          expect(record.containsKey('failure_code'), isFalse);
          // Retry is single-use: a ready record cannot be retried again.
          await expectLater(repo.retrySavedPlanning(), throwsStateError);
          expect(backend.planned, hasLength(2));
        },
      );
    }

    test(
      'stale snapshot on retry keeps the record (rejected) with the same IDs',
      () async {
        final backend = Backend();
        final repo = await failFirst(backend, 'PLANNER_DATABASE_UNAVAILABLE');
        backend.answers.add(workerFailure('SNAPSHOT_STALE'));
        await expectLater(
          repo.retrySavedPlanning(),
          throwsA(
            isA<RoutingRequestFailure>().having(
              (e) => e.code,
              'code',
              'SNAPSHOT_STALE',
            ),
          ),
        );
        final record = await saved();
        expect(record['status'], 'rejected');
        expect(record['request_id'], request);
        expect(record['snapshot_id'], snapshot);
        expect(record['failure_code'], 'SNAPSHOT_STALE');
        expect(
          NgoRoutingRepository.needsPlanningReconciliation(record),
          isTrue,
        );
        expect(NgoRoutingRepository.canRetrySavedPlanning(record), isFalse);
        await expectLater(repo.clearFinishedPlanning(), throwsStateError);
        expect(backend.begins, 1);
        expect(backend.statusReads, 0);
      },
    );

    test(
      'uncertain outcome on retry returns to pending and cannot be retried',
      () async {
        final backend = Backend();
        final repo = await failFirst(backend, 'VALIDATOR_DATABASE_UNAVAILABLE');
        backend.answers.add(
          workerFailure(
            'RPC_OUTCOME_UNKNOWN_RETRY_SAME_REQUEST',
            unknown: true,
          ),
        );
        await expectLater(
          repo.retrySavedPlanning(),
          throwsA(isA<RoutingRequestFailure>()),
        );
        final record = await saved();
        expect(record['status'], 'pending');
        expect(NgoRoutingRepository.canRetrySavedPlanning(record), isFalse);
        await expectLater(repo.retrySavedPlanning(), throwsStateError);
        expect(backend.planned, hasLength(2));
        expect(backend.begins, 1);
      },
    );

    test('pending (uncertain) records are never offered Try again', () async {
      final backend = Backend();
      backend.answers.add(
        workerFailure('RPC_OUTCOME_UNKNOWN_RETRY_SAME_REQUEST', unknown: true),
      );
      final repo = backend.repository();
      await expectLater(
        repo.generateRoute(['vehicle'], request, 'policy'),
        throwsA(isA<RoutingRequestFailure>()),
      );
      expect((await saved())['status'], 'pending');
      await expectLater(repo.retrySavedPlanning(), throwsStateError);
      expect(backend.planned, hasLength(1));
    });

    test(
      'failed health check before retry sends nothing and keeps the record',
      () async {
        final backend = Backend();
        await failFirst(backend, 'PLANNER_DATABASE_UNAVAILABLE');
        final before = await saved();
        final repo = backend.repository(
          ready: () async => throw RoutingRequestFailure(
            'Synthetic disconnected phone',
            code: 'PLANNER_HEALTH_CONNECTION_FAILED',
            phase: 'planner_health',
          ),
        );
        await expectLater(
          repo.retrySavedPlanning(),
          throwsA(isA<RoutingRequestFailure>()),
        );
        expect(await saved(), before);
        expect(backend.planned, hasLength(1));
        expect(backend.begins, 1);
      },
    );

    test(
      'an unavailable answer without a saved snapshot is not retryable',
      () async {
        SharedPreferences.setMockInitialValues({
          activeKey: jsonEncode({
            'request_id': request,
            'policy_id': 'policy',
            'vehicle_ids': ['vehicle'],
            'status': 'not_processed',
          }),
        });
        final backend = Backend();
        await expectLater(
          backend.repository().retrySavedPlanning(),
          throwsStateError,
        );
        expect(backend.planned, isEmpty);
        expect(backend.begins, 0);
      },
    );

    test('a saved route operation blocks Try again', () async {
      final backend = Backend();
      await failFirst(backend, 'PLANNER_DATABASE_UNAVAILABLE');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'ngo_route_operation_$owner',
        jsonEncode({'status': 'pending'}),
      );
      await expectLater(
        backend.repository().retrySavedPlanning(),
        throwsStateError,
      );
      expect(backend.planned, hasLength(1));
    });

    test(
      'Check connection returns the reported startup verification',
      () async {
        for (final reported in [true, null]) {
          final repo = NgoRoutingRepository(
            identity: () => owner,
            rpc: (name, _) async => fail('Health must not call $name'),
            plannerReady: () async {},
            plannerDatabaseVerified: () => reported,
          );
          expect(await repo.checkPlannerConnection(), reported);
        }
      },
    );
  });

  testWidgets('routes banner shows Try again and resends the same saved IDs', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(375, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    SharedPreferences.setMockInitialValues({
      activeKey: jsonEncode({
        'request_id': request,
        'snapshot_id': snapshot,
        'policy_id': 'policy',
        'vehicle_ids': ['vehicle'],
        'status': 'not_processed',
        'failure_code': 'VALIDATOR_DATABASE_UNAVAILABLE',
      }),
    });
    final planned = <Map<String, dynamic>>[];
    final repo = NgoRoutingRepository(
      identity: () => owner,
      planner: (body) async {
        planned.add(Map.of(body));
        return advisory(feasible: false);
      },
      rpc: (name, _) async {
        switch (name) {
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
            return fail('Unexpected RPC $name (no snapshot may be created)');
        }
      },
    );
    await tester.pumpWidget(MaterialApp(home: NgoRoutesPage(repository: repo)));
    await tester.pumpAndSettle();
    expect(find.text('Route validation unavailable'), findsOneWidget);
    expect(
      find.textContaining('has not been authorised or started'),
      findsOneWidget,
    );
    expect(find.textContaining('No candidate'), findsNothing);
    expect(find.text('Route request pending'), findsNothing);
    final retry = find.byKey(const Key('route-retry-saved'));
    expect(retry, findsOneWidget);
    await tester.ensureVisible(retry);
    await tester.pumpAndSettle();
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(planned, [
      {'request_id': request, 'snapshot_id': snapshot},
    ]);
    expect(find.text('Route validation unavailable'), findsNothing);
    expect((await repo.pendingPlanning())['status'], 'infeasible');
  });
}
