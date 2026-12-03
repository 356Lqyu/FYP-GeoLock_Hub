// Offline widget regression: no live Supabase or planner calls.
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/routing_diagnostics_page.dart';
import 'package:geolock_hub_app/routing/routing_worker_client.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final (code, status) in [
    ('SAVED_RESULT_NOT_READY', 404),
    ('SAVED_RESULT_NOT_OWNED', 404),
    ('SNAPSHOT_STALE', 409),
    ('UPSTREAM_OUTCOME_UNKNOWN_RETRY', 503),
  ]) {
    testWidgets('saved-result failure $code keeps the original request', (
      tester,
    ) async {
      const planning = {
        'request_id': '00000000-0000-4000-8000-000000000001',
        'snapshot_id': '00000000-0000-4000-8000-000000000002',
        'status': 'pending',
      };
      SharedPreferences.setMockInitialValues({
        'ngo_planning_request_synthetic-ngo': jsonEncode(planning),
      });
      var reads = 0;
      final worker = RoutingWorkerClient(
        baseUrl: 'http://127.0.0.1:8787',
        accessToken: () => 'synthetic-token',
        client: MockClient((request) async {
          reads++;
          expect(request.method, 'POST');
          expect(request.url.path, '/v1/planning-result');
          expect(jsonDecode(request.body), {
            'request_id': planning['request_id'],
            'snapshot_id': planning['snapshot_id'],
          });
          return http.Response(
            jsonEncode({
              'error': {'code': code},
            }),
            status,
          );
        }),
      );
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (_, _) async => fail('Unexpected database operation'),
        planner: (_) async => fail('Unexpected planning'),
        savedPlanner: worker.savedResult,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: RoutingDiagnosticsPage(
            repository: repo,
            operation: const {},
            planning: planning,
          ),
        ),
      );
      expect(reads, 0);
      final button = find.text('View saved route proposal');
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(
        find.text(
          'The saved route proposal could not be loaded. Your request is kept.',
        ),
        findsOneWidget,
      );
      // Codes and HTTP status stay inside the collapsed Technical details.
      expect(find.textContaining('code: $code'), findsNothing);
      final details = find.byKey(const Key('route-support-message-details'));
      await tester.ensureVisible(details);
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(find.textContaining('code: $code'), findsOneWidget);
      expect(find.textContaining('HTTP: $status'), findsOneWidget);
      expect(find.textContaining('Finish previous attempt'), findsNothing);
      expect(await repo.pendingPlanning(), planning);
      await expectLater(repo.clearFinishedPlanning(), throwsStateError);
    });
  }

  for (final pending in [false, true]) {
    for (final offline in [false, true]) {
      testWidgets(
        'one support entry with pending=$pending and offline=$offline',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(320, 900));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          if (pending) {
            SharedPreferences.setMockInitialValues({
              'ngo_planning_request_synthetic-ngo':
                  '{"status":"pending","request_id":"saved","snapshot_id":"snapshot"}',
            });
          }
          var unavailable = offline;
          var checks = 0;
          final repo = NgoRoutingRepository(
            identity: () => 'synthetic-ngo',
            rpc: (name, _) async => switch (name) {
              'list_my_vehicles' => {'vehicles': []},
              'get_my_claim_cards_v2' => [],
              'get_my_routing_overview' => {
                'contract': 'geolock.ngo-routing.v1',
                'ngo_id': 'synthetic-ngo',
                'policy_id': 'policy',
                'authorization_enforced': true,
                'eligible_tasks': [],
                'routes': [],
              },
              _ => fail('Unexpected RPC: $name'),
            },
            planner: (_) async => fail('Read-only refresh must not plan'),
            plannerReady: () async {
              checks++;
              if (unavailable) throw StateError('Planner offline');
            },
          );
          await tester.pumpWidget(
            MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: TextScaler.linear(1.3)),
                child: child!,
              ),
              home: NgoRoutesPage(repository: repo),
            ),
          );
          await tester.pumpAndSettle();
          final banner = find.byKey(const Key('route-status-banner'));
          final title = switch ((offline, pending)) {
            (true, true) => 'Planner unavailable · route request pending',
            (true, false) => 'Route planner unavailable',
            (false, true) => 'Route request pending',
            _ => null,
          };
          expect(banner, title == null ? findsNothing : findsOneWidget);
          if (title != null) {
            expect(find.text(title), findsOneWidget);
            final action = find.byKey(const Key('route-status-support'));
            final box = tester.getRect(banner);
            final button = tester.getRect(action);
            expect(box.right - button.right, lessThanOrEqualTo(20));
            expect(box.bottom - button.bottom, lessThanOrEqualTo(20));
            expect(
              button.top,
              greaterThan(tester.getBottomLeft(find.text(title)).dy),
            );
            expect(button.height, greaterThanOrEqualTo(48));
            expect(
              tester.getBottomLeft(banner).dy,
              lessThan(tester.getTopLeft(find.text('Vehicles')).dy),
            );
          }
          expect(find.byTooltip('Route support'), findsOneWidget);
          if (offline) {
            unavailable = false;
            await tester.tap(find.byTooltip('Refresh routes'));
            await tester.pumpAndSettle();
            expect(checks, 2);
            expect(banner, pending ? findsOneWidget : findsNothing);
            expect(
              find.text('Route request pending'),
              pending ? findsOneWidget : findsNothing,
            );
          }
          if (pending) {
            expect((await repo.pendingPlanning())['request_id'], 'saved');
            final generate = find.byKey(const Key('generate-route'));
            expect(tester.widget<FilledButton>(generate).onPressed, isNull);
          }
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'planner banner takes priority and clears after a successful support check',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var overviewReads = 0;
      var plannerOffline = true;
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, _) async {
          if (name == 'get_my_routing_overview') {
            overviewReads++;
            return {
              'contract': 'geolock.ngo-routing.v1',
              'ngo_id': 'synthetic-ngo',
              'policy_id': 'policy',
              'authorization_enforced': true,
              'eligible_tasks': [],
              'routes': [],
            };
          }
          if (name == 'list_my_vehicles') return {'vehicles': []};
          if (name == 'get_my_claim_cards_v2') return [];
          fail('Unexpected RPC: $name');
        },
        planner: (_) async => fail('No planning expected'),
        plannerReady: () async {
          if (plannerOffline) {
            throw RoutingRequestFailure(
              'Synthetic timeout',
              code: 'PLANNER_HEALTH_TIMEOUT',
              phase: 'planner_health',
            );
          }
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(1.2)),
            child: child!,
          ),
          home: NgoRoutesPage(repository: repo),
        ),
      );
      await tester.pumpAndSettle();
      final notice = find.byKey(const Key('route-status-banner'));
      final refresh = find.byKey(const Key('routes-refresh-notice'));
      final support = find.byKey(const Key('route-status-support'));
      expect(notice, findsOneWidget);
      expect(find.text('Route planner unavailable'), findsOneWidget);
      expect(
        find.text(
          'The planner is temporarily unavailable. Please try again later.',
        ),
        findsOneWidget,
      );
      expect(find.descendant(of: notice, matching: support), findsOneWidget);
      expect(refresh, findsNothing);
      expect(
        tester.getBottomLeft(notice).dy,
        lessThan(tester.getTopLeft(find.text('Vehicles')).dy),
      );

      await tester.pump(const Duration(seconds: 31));
      expect(notice, findsOneWidget);
      expect(find.text('Route planner unavailable'), findsOneWidget);
      expect(find.text('Route status needs refresh'), findsNothing);
      expect(refresh, findsNothing);
      await tester.ensureVisible(support);
      await tester.tap(support);
      await tester.pumpAndSettle();
      expect(find.text('Route support'), findsOneWidget);
      expect(find.text('Check connection'), findsOneWidget);
      plannerOffline = false;
      await tester.tap(find.text('Check connection'));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(overviewReads, 2);
      expect(notice, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('support shows a failed check only after a read-only attempt', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var checks = 0;
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      rpc: (_, _) async => throw StateError('Unexpected RPC'),
      planner: (_) async => throw StateError('Unexpected planning'),
      plannerReady: () async {
        checks++;
        throw RoutingRequestFailure(
          'Synthetic connection failure',
          code: 'PLANNER_HEALTH_TIMEOUT',
          phase: 'planner_health',
        );
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(1.2)),
          child: child!,
        ),
        home: RoutingDiagnosticsPage(
          repository: repo,
          operation: const {},
          planning: const {},
        ),
      ),
    );
    final result = find.byKey(const Key('planner-connection-result'));
    expect(result, findsNothing);
    await tester.tap(find.text('Check connection'));
    await tester.pumpAndSettle();
    expect(checks, 1);
    expect(result, findsOneWidget);
    expect(find.textContaining('Connection check failed'), findsOneWidget);
    expect(
      find.text('The planner connection check timed out.'),
      findsOneWidget,
    );
    final diagnostics = find.text('Connection diagnostics');
    await tester.ensureVisible(diagnostics);
    await tester.pumpAndSettle();
    await tester.tap(diagnostics);
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is SelectableText &&
            widget.data == 'Code: PLANNER_HEALTH_TIMEOUT',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('auth-free health check is available without an NGO session', (
    tester,
  ) async {
    var healthChecks = 0;
    var rpcCalls = 0;
    final repo = NgoRoutingRepository(
      identity: () => null,
      rpc: (_, _) async {
        rpcCalls++;
        throw StateError('No RPC expected');
      },
      planner: (_) async => throw StateError('No planning expected'),
      plannerReady: () async {
        healthChecks++;
      },
    );
    await tester.pumpWidget(MaterialApp(home: NgoRoutesPage(repository: repo)));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byTooltip('Route support'));
    await tester.tap(find.byTooltip('Route support'));
    await tester.pumpAndSettle();
    final button = find.text('Check connection');
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(
      healthChecks,
      2,
    ); // one automatic read on opening, one explicit check
    expect(rpcCalls, 0);
    expect(find.byKey(const Key('planner-configuration-error')), findsNothing);
    expect(
      find.text(
        'Planner is reachable for this project. This check does not confirm its database logins. '
        'No snapshot or route was created.',
      ),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  });

  for (final configured in [false, true]) {
    testWidgets('planner button visibility follows configuration: $configured', (
      tester,
    ) async {
      var healthChecks = 0;
      final writes = <String>[];
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          if (name == 'list_my_vehicles') return {'vehicles': []};
          if (name == 'get_my_claim_cards_v2') return [];
          if (name == 'get_my_routing_overview') {
            return {
              'contract': 'geolock.ngo-routing.v1',
              'ngo_id': 'synthetic-ngo',
              'policy_id': 'synthetic-policy',
              'authorization_enforced': true,
              'eligible_tasks': [],
              'routes': [],
            };
          }
          writes.add(name);
          throw StateError('Unexpected operation');
        },
        planner: configured
            ? (_) async => throw StateError('No planning')
            : null,
        plannerReady: configured
            ? () async {
                healthChecks++;
              }
            : null,
      );
      await tester.pumpWidget(
        MaterialApp(home: NgoRoutesPage(repository: repo)),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byTooltip('Route support'));
      await tester.tap(find.byTooltip('Route support'));
      await tester.pumpAndSettle();
      final button = find.text('Check connection');
      final warning = find.text(repo.plannerConfigurationMessage);
      expect(button, configured ? findsOneWidget : findsNothing);
      expect(warning, configured ? findsNothing : findsOneWidget);
      if (configured) {
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(healthChecks, 2);
        expect(
          find.text(
            'Planner is reachable for this project. This check does not confirm its database logins. '
            'No snapshot or route was created.',
          ),
          findsOneWidget,
        );
      }
      expect(writes, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
