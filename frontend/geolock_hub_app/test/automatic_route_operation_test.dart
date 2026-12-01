// Offline only: synthetic transports; optional replay of disposable PostgreSQL capture.
import 'dart:async';
import 'dart:convert';
import 'package:geolock_hub_app/routing/routing_worker_client.dart';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/ui/geolock_role_style.dart';
import 'option_c_fake_backend.dart';

Map<String, dynamic> receipt() => {
  'kind': 'DATABASE_AUTHORIZATION_RECEIPT',
  'ngo_id': 'ngo',
  'snapshot_id': 'snapshot',
  'request_id': 'request',
  'authorization_request_id': 'authorization-request',
  'authorization': {
    'snapshot_id': 'snapshot',
    'candidate_id': 'candidate',
    'departure_mode': 'AUTO_NOW',
    'planned_departure_at': '2026-10-27T00:00:00Z',
    'route_ids': ['route'],
  },
};
Map<String, dynamic> detail() => {
  'contract': 'geolock.ngo-routing.v1',
  'ngo_id': 'ngo',
  'route_id': 'route',
  'candidate_id': 'candidate',
  'snapshot_id': 'snapshot',
  'authorization_confirmed': true,
  'route_status': 'AUTHORISED',
  'vehicle_id': 'vehicle',
  'depot_road_node_id': '100',
  'total_distance_km': 3,
  'total_duration_min': 12,
  'departure_at': '2026-10-27T00:00:00Z',
  'actual_started_at': null,
  'can_close': false,
  'can_cancel': true,
  'depot': {'latitude': 3.0, 'longitude': 101.0},
  'stops': [
    {
      'task_id': 'task',
      'claim_id': 'claim',
      'title': 'Pickup',
      'pickup_latitude': 3.01,
      'pickup_longitude': 101.01,
      'pickup_road_node_id': '101',
      'stop_order': 1,
      'task_status': 'PLANNED',
      'load_kg': 20,
      'can_start': true,
      'can_complete': false,
    },
  ],
};

void main() {
  const attemptKey = 'ngo_route_operation_ngo';
  const historyKey = 'ngo_route_operation_history_ngo_request';
  const original = {
    'request_id': 'request',
    'snapshot_id': 'snapshot',
    'intent': 'GENERATE_AND_AUTHORIZE',
    'phase': 'combined',
    'status': 'infeasible',
    'policy_id': 'policy',
    'vehicle_ids': ['old-vehicle'],
  };
  Map<String, dynamic> terminalResponse([String? result = 'INFEASIBLE']) => {
    'kind': 'AUTHORIZATION_UNCONFIRMED',
    'ngo_id': 'ngo',
    'request_id': 'request',
    'snapshot_id': 'snapshot',
    'operation_terminal': result,
  };
  Future<void> finish(
    NgoRoutingRepository repo, [
    String terminal = 'INFEASIBLE',
  ]) => repo.finishTerminalRouteOperation(
    owner: 'ngo',
    requestId: 'request',
    snapshotId: 'snapshot',
    terminal: terminal,
  );
  for (final terminal in ['INFEASIBLE', 'REJECTED']) {
    test(
      'archives matching $terminal and preserves the original attempt and outcome',
      () async {
        final response = terminalResponse(terminal);
        final saved = {
          ...original,
          if (terminal == 'INFEASIBLE')
            'infeasible_response': {'outcome': 'INFEASIBLE', 'methods': []},
        };
        SharedPreferences.setMockInitialValues({attemptKey: jsonEncode(saved)});
        var reads = 0;
        final repo = NgoRoutingRepository(
          identity: () => 'ngo',
          rpc: (name, _) async => fail('Unexpected RPC: $name'),
          combinedPlanner: (_) async => fail('No planning during archive'),
          authorizationReader: (body) async {
            reads++;
            expect(body, {'request_id': 'request', 'snapshot_id': 'snapshot'});
            return response;
          },
        );
        await finish(repo, terminal);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(attemptKey), isNull);
        expect(jsonDecode(prefs.getString(historyKey)!), {
          ...saved,
          'terminal_response': response,
        });
        expect(reads, 1);
      },
    );
  }

  final refusedResponses = <String, Map<String, dynamic>>{
    'missing terminal': terminalResponse()..remove('operation_terminal'),
    'unconfirmed': terminalResponse(null),
    'wrong request': {...terminalResponse(), 'request_id': 'other'},
    'wrong snapshot': {...terminalResponse(), 'snapshot_id': 'other'},
    'wrong owner': {...terminalResponse(), 'ngo_id': 'other'},
    'changed outcome': terminalResponse('REJECTED'),
    'receipt': receipt(),
    'ambiguous mixed response': {
      ...terminalResponse(),
      'authorization': receipt()['authorization'],
    },
  };
  for (final entry in refusedResponses.entries) {
    test('terminal finish preserves active record for ${entry.key}', () async {
      final saved = jsonEncode(original);
      SharedPreferences.setMockInitialValues({attemptKey: saved});
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (name, _) async => fail('Unexpected RPC: $name'),
        authorizationReader: (_) async => entry.value,
      );
      await expectLater(
        finish(repo),
        throwsA(anyOf(isA<StateError>(), isA<FormatException>())),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(attemptKey), saved);
      expect(prefs.getString(historyKey), isNull);
    });
  }

  test('terminal finish preserves an already recorded authorization', () async {
    final saved = jsonEncode({
      ...original,
      'authorization': receipt()['authorization'],
    });
    SharedPreferences.setMockInitialValues({attemptKey: saved});
    final repo = NgoRoutingRepository(
      identity: () => 'ngo',
      rpc: (name, _) async => fail('Unexpected RPC: $name'),
      authorizationReader: (_) async =>
          fail('Recorded receipt blocks terminal finish'),
    );
    await expectLater(finish(repo), throwsStateError);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(attemptKey), saved);
    expect(prefs.getString(historyKey), isNull);
  });

  for (final failure in ['owner', 'record', 'network']) {
    test(
      'terminal finish preserves the request when $failure changes during verification',
      () async {
        final saved = jsonEncode(original);
        final updated = jsonEncode({
          ...original,
          'vehicle_ids': ['changed'],
        });
        SharedPreferences.setMockInitialValues({attemptKey: saved});
        final prefs = await SharedPreferences.getInstance();
        var owner = 'ngo';
        final repo = NgoRoutingRepository(
          identity: () => owner,
          rpc: (name, _) async => fail('Unexpected RPC: $name'),
          authorizationReader: (_) async {
            if (failure == 'owner') owner = 'another-ngo';
            if (failure == 'record') await prefs.setString(attemptKey, updated);
            if (failure == 'network') throw const SocketException('offline');
            return terminalResponse();
          },
        );
        await expectLater(
          finish(repo),
          throwsA(anyOf(isA<StateError>(), isA<SocketException>())),
        );
        expect(
          prefs.getString(attemptKey),
          failure == 'record' ? updated : saved,
        );
        expect(prefs.getString(historyKey), isNull);
      },
    );
  }

  setUp(() => SharedPreferences.setMockInitialValues({}));
  const capturePath = String.fromEnvironment('GEOLOCK_AUTOMATIC_LOCAL_CAPTURE');
  test(
    'actual disposable SQL receipt and route satisfy the combined Flutter contract',
    () async {
      final capture = routingObject(
        jsonDecode(File(capturePath).readAsStringSync()),
      );
      final actual = routingObject(capture['authorization']);
      final owned = routingObject(capture['ready_detail']);
      final repo = NgoRoutingRepository(
        identity: () => actual['ngo_id'] as String,
        rpc: (name, params) async {
          if (name == 'begin_my_routing_snapshot') {
            return {
              'ngo_id': actual['ngo_id'],
              'snapshot_id': actual['snapshot_id'],
            };
          }
          if (name == 'get_my_authorized_route') return owned;
          throw StateError(
            'Replay does not execute pickup or authorization writes',
          );
        },
        combinedPlanner: (body) async {
          expect(body['authorize_on_success'], true);
          expect(body['request_id'], actual['request_id']);
          return actual;
        },
        authorizationCapabilities: (_) async => {
          'ngo_id': actual['ngo_id'],
          'contract': 'geolock.routing-auto-now.v1',
          'automatic_departure': true,
          'combined_generation_enabled': true,
        },
        authorizationReader: (_) async => actual,
      );
      final result = await repo.generateAndAuthorize(
        [owned['vehicle_id'] as String],
        actual['request_id'] as String,
        'captured-local-policy',
      );
      expect(
        routingRows(result['routes']).single['route_id'],
        owned['route_id'],
      );
      expect(owned['actual_started_at'], isNull);
      expect(owned['authorization_confirmed'], true);
    },
    skip: capturePath.isEmpty ? 'Run with disposable SQL capture path' : false,
  );

  test(
    'unknown operation survives restart and cannot be cleared or replaced',
    () async {
      SharedPreferences.setMockInitialValues({
        'ngo_route_operation_ngo': jsonEncode({
          'request_id': 'original',
          'snapshot_id': 'snapshot',
          'policy_id': 'policy',
          'vehicle_ids': ['vehicle'],
          'intent': 'GENERATE_AND_AUTHORIZE',
          'status': 'authorization_unknown',
          'phase': 'combined',
        }),
      });
      var writes = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (_, _) async {
          writes++;
          return {};
        },
        combinedPlanner: (_) async {
          writes++;
          return {};
        },
        authorizationCapabilities: (_) async => {},
        authorizationReader: (_) async => {
          'ngo_id': 'ngo',
          'kind': 'AUTHORIZATION_UNCONFIRMED',
          'snapshot_id': 'snapshot',
          'request_id': 'original',
        },
      );
      await expectLater(
        repo.generateAndAuthorize(['vehicle'], 'replacement', 'policy'),
        throwsStateError,
      );
      await expectLater(repo.finishRouteOperation(), throwsStateError);
      expect((await repo.routeOperation())['request_id'], 'original');
      expect(writes, 0);
    },
  );

  test(
    'committed active authorization can archive independently of route closure',
    () async {
      SharedPreferences.setMockInitialValues({
        'ngo_route_operation_ngo': jsonEncode({
          'request_id': 'request',
          'snapshot_id': 'snapshot',
          'intent': 'GENERATE_AND_AUTHORIZE',
          'status': 'authorized',
        }),
      });
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (name, _) async => {
          ...detail(),
          'route_status': 'AUTHORISED',
          'authorization_confirmed': true,
        },
        authorizationReader: (body) async => {
          ...receipt(),
          'request_id': body['request_id'],
          'snapshot_id': body['snapshot_id'],
        },
      );
      await repo.finishRouteOperation();
      expect(await repo.routeOperation(), isEmpty);
      expect(
        (await SharedPreferences.getInstance()).getString(
          'ngo_route_operation_history_ngo_request',
        ),
        isNotNull,
      );
    },
  );
  test(
    'preflight preserves sanitized rejection status without snapshot write',
    () async {
      SharedPreferences.setMockInitialValues({});
      var writes = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (_, _) async {
          writes++;
          throw StateError('No write permitted');
        },
        authorizationCapabilities: (_) async => throw RoutingRequestFailure(
          'Capability read rejected',
          code: 'DATABASE_REJECTED_REQUEST',
          phase: 'authorization_capabilities_read',
          httpStatus: 409,
          outcomeUnknown: false,
        ),
        combinedPlanner: (_) async => throw StateError('No planning permitted'),
        authorizationReader: (_) async =>
            throw StateError('No receipt lookup required before snapshot'),
      );
      await expectLater(
        repo.generateAndAuthorize(['vehicle'], 'same-request', 'policy'),
        throwsA(isA<RoutingRequestFailure>()),
      );
      final saved = await repo.routeOperation();
      expect(saved['failure_code'], 'DATABASE_REJECTED_REQUEST');
      expect(saved['failure_http_status'], 409);
      expect(saved['phase'], 'preflight');
      expect(saved['request_id'], 'same-request');
      expect(saved['snapshot_id'], isNull);
      expect(writes, 0);
    },
  );
  test(
    'duplicate taps share one operation, one snapshot and one combined request',
    () async {
      var begins = 0, plans = 0;
      var receiptReads = 0;
      final done = Completer<Object?>();
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (name, params) async {
          if (name == 'begin_my_routing_snapshot') {
            begins++;
            expect(params['p_request'], 'request');
            return {'ngo_id': 'ngo', 'snapshot_id': 'snapshot'};
          }
          if (name == 'get_my_authorized_route') return detail();
          throw StateError('Unexpected write $name');
        },
        authorizationCapabilities: (_) async => {
          'ngo_id': 'ngo',
          'contract': 'geolock.routing-auto-now.v1',
          'automatic_departure': true,
          'combined_generation_enabled': true,
        },
        authorizationReader: (_) async {
          receiptReads++;
          return receipt();
        },
        combinedPlanner: (body) {
          plans++;
          expect(body['authorize_on_success'], true);
          return done.future;
        },
      );
      final first = repo.generateAndAuthorize(['vehicle'], 'request', 'policy');
      final second = repo.generateAndAuthorize(
        ['vehicle'],
        'different-tap-id',
        'policy',
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      done.complete(receipt());
      expect((await first)['authorization'], (await second)['authorization']);
      expect(begins, 1);
      expect(plans, 1);
      expect(receiptReads, 1);
      expect(await repo.routeOperation(), isEmpty);
      expect(
        (await SharedPreferences.getInstance()).getString(
          'ngo_route_operation_history_ngo_request',
        ),
        isNotNull,
      );
      expect(plans, 1);
    },
  );

  test(
    'unknown combined response automatically reads the committed receipt without replanning',
    () async {
      var begins = 0, plans = 0, reads = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (name, params) async {
          if (name == 'begin_my_routing_snapshot') {
            begins++;
            return {'ngo_id': 'ngo', 'snapshot_id': 'snapshot'};
          }
          if (name == 'get_my_authorized_route') return detail();
          throw StateError('Unexpected operation');
        },
        authorizationCapabilities: (_) async => {
          'ngo_id': 'ngo',
          'contract': 'geolock.routing-auto-now.v1',
          'automatic_departure': true,
          'combined_generation_enabled': true,
        },
        combinedPlanner: (_) async {
          plans++;
          throw TimeoutException('synthetic lost response');
        },
        authorizationReader: (body) async {
          reads++;
          expect(body, {'request_id': 'request', 'snapshot_id': 'snapshot'});
          return receipt();
        },
      );
      final recovered = await repo.generateAndAuthorize(
        ['vehicle'],
        'request',
        'policy',
      );
      final saved = await repo.routeOperation();
      expect(saved, isEmpty);
      expect(
        (await SharedPreferences.getInstance()).getString(
          'ngo_route_operation_history_ngo_request',
        ),
        isNotNull,
      );
      expect(recovered['kind'], 'DATABASE_AUTHORIZATION_RECEIPT');
      expect(begins, 1);
      expect(plans, 1);
      // One receipt read reconciles the uncertain combined response; a second
      // fresh receipt read authorizes local archival.
      expect(reads, 2);
    },
  );

  test(
    'NOT_FOUND remains uncertain; explicit resume preserves snapshot and request',
    () async {
      var begins = 0, plans = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (name, params) async {
          if (name == 'begin_my_routing_snapshot') {
            begins++;
            return {'ngo_id': 'ngo', 'snapshot_id': 'snapshot'};
          }
          if (name == 'get_my_authorized_route') return detail();
          throw StateError('Unexpected operation');
        },
        authorizationCapabilities: (_) async => {
          'ngo_id': 'ngo',
          'contract': 'geolock.routing-auto-now.v1',
          'automatic_departure': true,
          'combined_generation_enabled': true,
        },
        combinedPlanner: (body) async {
          plans++;
          expect(body['request_id'], 'request');
          expect(body['snapshot_id'], 'snapshot');
          if (plans == 1) throw TimeoutException('synthetic');
          return receipt();
        },
        authorizationReader: (_) async => {
          'kind': 'AUTHORIZATION_UNCONFIRMED',
          'ngo_id': 'ngo',
          'snapshot_id': 'snapshot',
          'request_id': 'request',
        },
      );
      await expectLater(
        repo.generateAndAuthorize(['vehicle'], 'request', 'policy'),
        throwsA(isA<TimeoutException>()),
      );
      await repo.reconcileRouteOperation();
      expect(plans, 1);
      expect((await repo.routeOperation())['status'], 'authorization_unknown');
      await repo.resumeRouteOperation();
      expect(plans, 2);
      expect(begins, 1);
    },
  );

  test('missing database contract stops before snapshot creation', () async {
    var calls = 0;
    final repo = NgoRoutingRepository(
      identity: () => 'ngo',
      rpc: (_, _) async {
        calls++;
        return {};
      },
      authorizationCapabilities: (_) async => {
        'ngo_id': 'ngo',
        'contract': 'old',
        'automatic_departure': false,
      },
      combinedPlanner: (_) async {
        calls++;
        return {};
      },
      authorizationReader: (_) async => {},
    );
    await expectLater(
      repo.generateAndAuthorize(['vehicle'], 'request', 'policy'),
      throwsStateError,
    );
    expect(calls, 0);
  });

  // Replaces the former page test "route button loading covers generation and
  // authorization" (old Generate & Authorize page flow, removed by Option C).
  testWidgets(
    'Generate Route → Start Route: card, deadline, uncertain start recovery, '
    'single first-stop dispatch and automatic continuation',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 2600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final b = Backend()
        ..startGate = Completer<void>()
        ..loseStartResponse =
            true // the transaction commits, response lost
        ..failReceiptReads = 1; // and the immediate receipt read also fails
      await tester.pumpWidget(
        MaterialApp(
          home: NgoRoutesPage(
            repository: b.repo(),
            mapBuilder: (markers) => Text('Map markers: ${markers.length}'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pumpAndSettle();

      // 1. Generate Route: advisory only.
      final generate = find.byKey(const Key('generate-route'));
      final heading = find.widgetWithText(GeoSectionTitle, 'Proposed route');
      final pickupHeading = find.widgetWithText(
        GeoSectionTitle,
        'Your pickup routes',
      );
      expect(find.text('Generate Route'), findsOneWidget);
      expect(find.text('Generate & Authorize Route'), findsNothing);
      expect(heading, findsNothing);
      await tester.tap(generate);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(b.planCalls, 1);
      expect(b.routeId, isNull, reason: 'generation authorises nothing');
      expect(b.calls, isNot(contains('authorize_my_routing_candidate')));

      // 2. Candidate card and server-clock deadline.
      final summary = find.byKey(const Key('generated-route-card'));
      expect(summary, findsOneWidget);
      expect(heading, findsOneWidget);
      final headingText = find.descendant(
        of: heading,
        matching: find.text('Proposed route'),
      );
      final pickupHeadingText = find.descendant(
        of: pickupHeading,
        matching: find.text('Your pickup routes'),
      );
      expect(
        tester.widget<Text>(headingText).style,
        tester.widget<Text>(pickupHeadingText).style,
      );
      expect(
        tester.getTopLeft(headingText).dx,
        tester.getTopLeft(pickupHeadingText).dx,
      );
      expect(tester.getTopLeft(heading).dy, tester.getBottomLeft(generate).dy);
      expect(tester.getBottomLeft(heading).dy, tester.getTopLeft(summary).dy);
      Finder summaryText(String value) =>
          find.descendant(of: summary, matching: find.text(value));
      expect(summaryText('Proposed'), findsOneWidget);
      expect(summaryText('Pickup stops'), findsOneWidget);
      expect(summaryText('2'), findsOneWidget);
      expect(summaryText('9.00 km'), findsOneWidget);
      expect(summaryText('40.00 min'), findsOneWidget);
      expect(summaryText('Proposed route'), findsNothing);
      final viewDetails = summaryText('View Route Details');
      await tester.tap(viewDetails);
      await tester.pumpAndSettle();
      expect(summaryText('Proposed route'), findsOneWidget);
      await tester.tap(viewDetails);
      await tester.pumpAndSettle();
      final validity = tester.widget<Text>(
        find.byKey(const Key('generated-route-validity')),
      );
      expect(validity.data, startsWith('Start by '));
      expect(validity.data, contains(' left'));
      final start = find.byKey(const Key('start-generated-route'));
      expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
      expect(find.text('Start Route'), findsOneWidget);

      // 3. Start Route with an uncertain outcome; button is single-flight.
      await tester.ensureVisible(start);
      await tester.tap(start);
      await tester.pump();
      expect(find.text('Starting route…'), findsOneWidget);
      expect(tester.widget<FilledButton>(start).onPressed, isNull);
      expect(
        tester.widget<FilledButton>(generate).onPressed,
        isNull,
        reason: 'no new generation while a start is in flight',
      );
      await tester.tap(start, warnIfMissed: false);
      b.startGate!.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        b.calls.where((c) => c == 'authorize_and_start_my_route'),
        hasLength(1),
      );
      expect(b.states, ['DISPATCHED', 'PLANNED'], reason: 'it committed');
      expect(
        find.textContaining('route start was not confirmed'),
        findsOneWidget,
        reason: 'uncertain outcome is reported, not treated as failure',
      );

      // 4. Recovery: the refreshed status offers to open the started route
      //    from its saved receipt; nothing is re-sent.
      final open = find.byKey(const Key('start-generated-route'));
      expect(find.text('Open started route'), findsOneWidget);
      expect(tester.widget<FilledButton>(open).onPressed, isNotNull);
      await tester.ensureVisible(open);
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(
        b.calls.where((c) => c == 'authorize_and_start_my_route'),
        hasLength(1),
        reason: 'recovered from the receipt, never a second start',
      );
      expect(b.startedClaims, isEmpty, reason: 'app never starts stop 1');
      expect(find.text('Route details'), findsOneWidget);
      expect(
        find.text(
          'Route started. Complete the current pickup after collection.',
        ),
        findsNothing,
      );
      expect(find.byKey(const Key('start-route')), findsNothing);

      // 5. Complete stop 1 → stop 2 starts automatically (Start consent kept).
      Future<void> completeVisible() async {
        final enabled = find.byWidgetPredicate(
          (w) =>
              w is FilledButton &&
              w.onPressed != null &&
              w.child is Text &&
              (w.child as Text).data == 'Complete pickup',
        );
        expect(enabled, findsOneWidget);
        await tester.ensureVisible(enabled);
        await tester.tap(enabled);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();
      }

      await completeVisible();
      expect(b.states, ['COLLECTED', 'DISPATCHED']);
      expect(b.startedClaims, ['c1'], reason: 'only stop 2 is started by app');
      await completeVisible();
      expect(b.states, ['COLLECTED', 'COLLECTED']);
      expect(b.startedClaims, ['c1']);
      expect(
        b.calls.where((c) => c == 'authorize_and_start_my_route'),
        hasLength(1),
      );
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(pickupHeading, findsOneWidget);
      expect(summary, findsNothing);
      expect(heading, findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
