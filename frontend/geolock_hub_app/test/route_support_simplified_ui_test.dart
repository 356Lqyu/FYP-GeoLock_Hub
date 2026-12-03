// Route Support simplification: plain-language summary, collapsed technical
// details, simple labels and per-outcome messages. Synthetic RPCs only.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/routing_diagnostics_page.dart';
import 'package:geolock_hub_app/routing/routing_feedback.dart';
import 'package:shared_preferences/shared_preferences.dart';

const owner = 'ngo';
const request = '00000000-0000-4000-8000-000000000001';
const snapshot = '00000000-0000-4000-8000-000000000002';
const candidate = '00000000-0000-4000-8000-000000000003';
const recoveryRpc = 'get_my_historical_planning_recovery';

const planning = <String, dynamic>{
  'request_id': request,
  'snapshot_id': snapshot,
  'policy_id': 'policy',
  'vehicle_ids': ['vehicle'],
  'status': 'rejected',
  'failure_code': 'SNAPSHOT_STALE',
  'phase': 'planner_http',
  'failure_http_status': 409,
};

Map<String, dynamic> evidence(String outcome) => {
  'contract': 'geolock.historical-planning-recovery.v1',
  'ngo_id': owner,
  'request_id': request,
  'snapshot_id': snapshot,
  'outcome': outcome,
  'checked_at': '2026-12-02T15:00:00Z',
  'horizon_end': '2026-12-02T14:00:00Z',
  'candidate_ids': outcome == 'EXPIRED_NO_COMMIT' ? [] : [candidate],
  'attested_candidate_ids': [],
  'route_ids': outcome == 'COMMITTED_ROUTE' ? [candidate] : [],
  'receipt_request_ids': [],
};

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      'ngo_planning_request_$owner': jsonEncode(planning),
    });
  });

  Future<void> open(WidgetTester tester, NgoRoutingRepository repo) async {
    await tester.binding.setSurfaceSize(const Size(400, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    // Pushed over a host page, as from Pickup Routes, so a successful close can pop it.
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const Scaffold()),
    );
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => RoutingDiagnosticsPage(
          repository: repo,
          operation: const {},
          planning: planning,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder button) async {
    if (button.evaluate().isEmpty) {
      await tester.scrollUntilVisible(
        button,
        120,
        scrollable: find.byType(Scrollable).first,
      );
    }
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'a saved request shows a plain summary; IDs and codes stay collapsed',
    (tester) async {
      await open(
        tester,
        NgoRoutingRepository(
          identity: () => owner,
          rpc: (name, _) async =>
              fail('Opening Route Support must not call $name'),
          planner: (_) async => fail('Must not plan'),
          savedPlanner: (_) async => fail('Must not read until asked'),
        ),
      );
      expect(find.text(savedPlanningSummary), findsOneWidget);
      for (final hidden in [
        request,
        snapshot,
        'SNAPSHOT_STALE',
        'planner_http',
        'HTTP: 409',
      ]) {
        expect(find.textContaining(hidden), findsNothing, reason: hidden);
      }
      expect(find.text('Check request status'), findsOneWidget);
      expect(find.text('View saved route proposal'), findsOneWidget);
      for (final old in [
        'Check historical outcome (read only)',
        'View saved Proposed result (read only)',
        'Retire this planning request',
      ]) {
        expect(find.text(old), findsNothing, reason: old);
      }
      expect(find.text('Close old request'), findsNothing);
      await tap(tester, find.byKey(const Key('planning-technical-details')));
      for (final shown in [
        'Request: $request',
        'Snapshot: $snapshot',
        'Original failure: SNAPSHOT_STALE',
        'Stage: planner_http',
        'HTTP: 409',
      ]) {
        expect(find.textContaining(shown), findsOneWidget, reason: shown);
      }
    },
  );

  for (final outcome in [
    'EXPIRED_NO_COMMIT',
    'EXPIRED_UNATTESTED',
    'CANDIDATE_EXISTS',
    'COMMITTED_ROUTE',
    'UNCONFIRMED',
  ]) {
    testWidgets('Check request status explains $outcome', (tester) async {
      var reads = 0;
      final repo = NgoRoutingRepository(
        identity: () => owner,
        rpc: (name, params) async {
          expect(name, recoveryRpc);
          expect(params, {'p_request': request, 'p_snapshot': snapshot});
          reads++;
          return evidence(outcome);
        },
        planner: (_) async => fail('Must not plan'),
      );
      await open(tester, repo);
      await tap(tester, find.text('Check request status'));
      expect(reads, 1);
      expect(find.text(historicalOutcomeMessage(outcome)), findsOneWidget);
      final closable = NgoRoutingRepository.terminalHistoricalOutcomes.contains(
        outcome,
      );
      if (!closable) {
        expect(find.text('Close old request'), findsNothing);
        expect(await repo.pendingPlanning(), planning);
        return;
      }
      await tester.scrollUntilVisible(
        find.text('Close old request'),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tap(tester, find.text('Close old request'));
      expect(find.text('Close this old request?'), findsOneWidget);
      expect(find.textContaining(request), findsNothing);
      await tap(tester, find.text('Keep request'));
      expect(reads, 1);
      expect(await repo.pendingPlanning(), planning);
      await tap(tester, find.text('Close old request'));
      await tap(tester, find.text('Close request'));
      expect(reads, 2, reason: 'closing re-checks the server first');
      expect(await repo.pendingPlanning(), isEmpty);
    });
  }

  // Two unsafe server answers rejected at different layers: the ownership
  // guard (_owned) and the recovery-contract identity check.
  for (final (label, response, detail) in [
    (
      'another NGO',
      {...evidence('EXPIRED_UNATTESTED'), 'ngo_id': 'other'},
      'Backend ownership mismatch',
    ),
    (
      'another snapshot',
      {...evidence('EXPIRED_UNATTESTED'), 'snapshot_id': candidate},
      'Historical planning outcome did not match',
    ),
  ]) {
    testWidgets(
      'a failed status check ($label) is friendly, keeps the request and hides details',
      (tester) async {
        final repo = NgoRoutingRepository(
          identity: () => owner,
          rpc: (name, _) async => response,
          planner: (_) async => fail('Must not plan'),
        );
        await open(tester, repo);
        await tap(tester, find.text('Check request status'));
        expect(
          find.text(
            'We could not check this request right now. It is kept; please try again.',
          ),
          findsOneWidget,
        );
        expect(find.text('Close old request'), findsNothing);
        expect(await repo.pendingPlanning(), planning);
        // The cause is collapsed by default and shown only on request.
        expect(find.textContaining(detail), findsNothing);
        await tap(
          tester,
          find.byKey(const Key('route-support-message-details')),
        );
        expect(find.textContaining(detail), findsOneWidget);
      },
    );
  }

  test('every outcome message is plain language without internal codes', () {
    for (final outcome in [
      'EXPIRED_NO_COMMIT',
      'EXPIRED_UNATTESTED',
      'CANDIDATE_EXISTS',
      'COMMITTED_ROUTE',
      'UNCONFIRMED',
      'SOMETHING_NEW',
    ]) {
      final message = historicalOutcomeMessage(outcome);
      expect(message, isNot(contains('_')));
      expect(message.toLowerCase(), isNot(contains('candidate')));
      expect(message.toLowerCase(), isNot(contains('snapshot')));
    }
    expect(
      historicalOutcomeMessage('SOMETHING_NEW'),
      historicalOutcomeMessage('UNCONFIRMED'),
    );
  });
}
