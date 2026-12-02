// Offline only: synthetic RPC transport, no backend.
import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:geolock_hub_app/routing/claim_coordination.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/unsuccessful_pickup.dart';

Map<String, dynamic> routeDetail({
  String status = 'DISPATCHED',
  bool canComplete = true,
}) => {
  'contract': 'geolock.ngo-routing.v1',
  'ngo_id': 'ngo',
  'route_id': 'route',
  'authorization_confirmed': true,
  'stops': [
    {
      'task_id': 'task',
      'claim_id': 'claim',
      'source_type': 'HUB_BATCH',
      'task_status': status,
      'can_complete': canComplete,
    },
  ],
};

Map<String, dynamic> reportReceipt([Map<String, dynamic> extra = const {}]) => {
  'contract': 'geolock.unsuccessful-pickup-report.v1',
  'outcome': 'REPORTED',
  'claim_id': 'claim',
  'case_id': 'case',
  'route_id': 'route',
  'task_id': 'task',
  'reason': 'SOURCE_UNAVAILABLE',
  'case_status': 'OPEN',
  'evidence_round': 1,
  'released': false,
  ...extra,
};

const savedKey = 'ngo_unsuccessful_report_ngo_claim';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'reports only the current dispatched stop and clears the request',
    () async {
      final calls = <String, Map<String, dynamic>>{};
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (name, args) async {
          calls[name] = Map.of(args);
          return switch (name) {
            'get_my_authorized_route' => routeDetail(),
            'report_my_unsuccessful_pickup' => reportReceipt(),
            _ => fail('Unexpected RPC: $name'),
          };
        },
      );
      final result = await repo.reportUnsuccessfulPickup(
        'route',
        'task',
        'SOURCE_UNAVAILABLE',
      );
      expect(result['released'], false);
      final args = calls['report_my_unsuccessful_pickup']!;
      expect(args['p_claim'], 'claim');
      expect(args['p_reason'], 'SOURCE_UNAVAILABLE');
      expect(args['p_request'], isA<String>());
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(savedKey), isNull);
    },
  );

  for (final (label, detail) in [
    ('a stop that is not dispatched', routeDetail(status: 'ASSIGNED')),
    ('a stop the backend cannot complete', routeDetail(canComplete: false)),
  ]) {
    test('refuses $label without calling the report RPC', () async {
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (name, _) async => name == 'get_my_authorized_route'
            ? detail
            : fail('Unexpected RPC: $name'),
      );
      await expectLater(
        repo.reportUnsuccessfulPickup('route', 'task', 'OTHER'),
        throwsStateError,
      );
    });
  }

  test('an uncertain outcome retries with the same request ID', () async {
    final requests = <Object?>[];
    var lose = true;
    var detailReads = 0;
    final repo = NgoRoutingRepository(
      identity: () => 'ngo',
      rpc: (name, args) async {
        if (name == 'get_my_authorized_route') {
          detailReads++;
          return routeDetail();
        }
        requests.add(args['p_request']);
        if (lose) {
          lose = false;
          throw TimeoutException('lost');
        }
        return reportReceipt();
      },
    );
    await expectLater(
      repo.reportUnsuccessfulPickup('route', 'task', 'SOURCE_UNAVAILABLE'),
      throwsA(isA<TimeoutException>()),
    );
    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString(savedKey)!) as Map;
    expect(saved['request_id'], requests.single);
    await repo.reportUnsuccessfulPickup('route', 'task', 'SOURCE_UNAVAILABLE');
    expect(requests, hasLength(2));
    expect(requests[1], requests[0]);
    expect(detailReads, 1, reason: 'the retry replays the saved request');
    expect(prefs.getString(savedKey), isNull);
  });

  test('a definite database refusal forgets the request', () async {
    final repo = NgoRoutingRepository(
      identity: () => 'ngo',
      rpc: (name, _) async => name == 'get_my_authorized_route'
          ? routeDetail()
          : throw const PostgrestException(
              message: 'CURRENT_DISPATCHED_PICKUP_REQUIRED',
              code: 'P0001',
            ),
    );
    await expectLater(
      repo.reportUnsuccessfulPickup('route', 'task', 'OTHER'),
      throwsA(isA<PostgrestException>()),
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(savedKey), isNull);
  });

  for (final (label, bad) in [
    ('a released receipt', reportReceipt({'released': true})),
    ('another claim', reportReceipt({'claim_id': 'other'})),
    ('another contract', reportReceipt({'contract': 'x'})),
  ]) {
    test('rejects $label', () async {
      final repo = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (name, _) async =>
            name == 'get_my_authorized_route' ? routeDetail() : bad,
      );
      await expectLater(
        repo.reportUnsuccessfulPickup('route', 'task', 'OTHER'),
        throwsFormatException,
      );
    });
  }

  testWidgets('reason sheet requires a reason and says nothing is released', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 790);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    String? picked = 'unset';
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async =>
                picked = await showUnsuccessfulPickupSheet(context, hub: true),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Nothing is released by this report'),
      findsOneWidget,
    );
    expect(find.textContaining('hub admin'), findsOneWidget);
    final submit = find.byKey(const Key('submit-unsuccessful-pickup'));
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    await tester.tap(
      find.byKey(const Key('unsuccessful-reason-ITEMS_NOT_READY')),
    );
    await tester.pump();
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(picked, 'ITEMS_NOT_READY');
    expect(tester.takeException(), isNull);
  });

  test('report line appears only for NGO-reported cases', () {
    expect(
      unsuccessfulPickupReportLine({
        'origin': 'NGO_REPORTED_NO_HANDOVER',
        'report_reason': 'HANDOVER_REFUSED',
      }),
      'NGO reported an unsuccessful pickup: Handover refused.',
    );
    expect(unsuccessfulPickupReportLine({'origin': null}), isNull);
    expect(unsuccessfulPickupReportLine({}), isNull);
  });

  testWidgets('reconciliation page shows the NGO report reason', (
    tester,
  ) async {
    final repo = ClaimCoordinationRepository(
      identity: () => 'donor',
      rpc: (name, args) async => {
        'contract': 'geolock.claim-coordination.v2',
        'claim_id': 'claim',
        'case_id': 'case',
        'case_status': 'OPEN',
        'origin': 'NGO_REPORTED_NO_HANDOVER',
        'report_reason': 'SOURCE_UNAVAILABLE',
        'evidence_round': 1,
        'evidence_version': 1,
        'can_submit': true,
        'can_resolve': false,
        'can_request_review': false,
        'can_accept_review': false,
        'blocker': 'AWAITING_COUNTERPART',
        'statements': [
          {'round': 1, 'participant': 'NGO', 'handover_confirmed': false},
        ],
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: ClaimReconciliationPage(
          claimId: 'claim',
          viewerRole: 'DONOR',
          sourceType: 'DIRECT_DONATION',
          repository: repo,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(
        'NGO reported an unsuccessful pickup: Donor or hub unavailable.',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
