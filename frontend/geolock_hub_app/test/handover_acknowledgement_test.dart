// Offline only: synthetic RPC transport, no backend.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:geolock_hub_app/claim_pickup_detail_reader.dart';
import 'package:geolock_hub_app/donation_pages.dart';
import 'package:geolock_hub_app/handover/handover_acknowledgement.dart';
import 'package:geolock_hub_app/ui/geolock_role_style.dart' show GeoTone;

const claimA = 'c0000000-0000-4000-8000-00000000000a';
const claimB = 'c0000000-0000-4000-8000-00000000000b';
const donation = '1f0c9a2b-0000-4000-8000-000000000001';
const batchA = '7e41d003-0000-4000-8000-000000000001';
const batchB = '9ef19aac-0000-4000-8000-000000000002';

Map<String, dynamic> row({
  String claim = claimA,
  bool hub = false,
  String batch = batchA,
  String status = 'AWAITING_CONFIRMATION',
  String? disputeState,
  String? reason,
  bool canAcknowledge = false,
  bool canRespond = false,
  Object? ngoCollected,
  String? ngoNote,
}) => {
  'claim_id': claim,
  'source_type': hub ? 'HUB_BATCH' : 'DIRECT_DONATION',
  'donation_id': hub ? null : donation,
  'batch_id': hub ? batch : null,
  'reference': 'ignored',
  'title': hub ? 'Food batch' : 'Rice and canned food',
  'ngo_name': 'Hope Foundation',
  'counterpart_role': hub ? 'HUB_ADMIN' : 'DONOR',
  'completed_at': '2026-12-02T06:05:00Z',
  'deadline': '2026-12-03T06:05:00Z',
  'status': status,
  'dispute_state': disputeState,
  'handed_over': status == 'CONFIRMED'
      ? true
      : (status == 'DISPUTED' ? false : null),
  'reason': reason,
  'acknowledged_at': status == 'CONFIRMED' || status == 'DISPUTED'
      ? '2026-12-02T07:00:00Z'
      : null,
  'response_deadline': status == 'DISPUTED' ? '2026-12-03T07:00:00Z' : null,
  'ngo_collected': ngoCollected,
  'ngo_note': ngoNote,
  'ngo_responded_at': ngoCollected == null ? null : '2026-12-02T08:00:00Z',
  'can_acknowledge': canAcknowledge,
  'can_respond': canRespond,
};

/// Stateful fake of the three RPCs.
class FakeHandoverBackend {
  FakeHandoverBackend(this.rows);
  final List<Map<String, dynamic>> rows;
  final calls = <(String, Map<String, dynamic>)>[];
  Object? failNext;

  Future<Object?> call(String name, Map<String, dynamic> params) async {
    calls.add((name, Map.of(params)));
    if (failNext case final error?) {
      failNext = null;
      throw error;
    }
    switch (name) {
      case 'get_my_handover_acknowledgements':
        return {
          'contract': 'geolock.handover-acknowledgements.v1',
          'rows': [for (final r in rows) Map.of(r)],
        };
      case 'acknowledge_my_handover':
        final i = rows.indexWhere((r) => r['claim_id'] == params['p_claim']);
        final yes = params['p_handed_over'] == true;
        rows[i] = {
          ...rows[i],
          'status': yes ? 'CONFIRMED' : 'DISPUTED',
          'dispute_state': yes ? null : 'AWAITING_NGO',
          'reason': params['p_reason'],
          'acknowledged_at': '2026-12-02T07:00:00Z',
          'can_acknowledge': false,
        };
        return {
          'contract': 'geolock.handover-acknowledgement.v1',
          'outcome': yes ? 'CONFIRMED' : 'DISPUTED',
          'claim_id': params['p_claim'],
          'custody_changed': false,
        };
      case 'respond_to_my_handover_dispute':
        final i = rows.indexWhere((r) => r['claim_id'] == params['p_claim']);
        final collected = params['p_collected'] == true;
        rows[i] = {
          ...rows[i],
          'dispute_state': collected ? 'NGO_MAINTAINS' : 'NGO_WITHDREW',
          'ngo_collected': collected,
          'ngo_note': params['p_note'],
          'can_respond': false,
        };
        return {
          'contract': 'geolock.handover-dispute-response.v1',
          'claim_id': params['p_claim'],
          'custody_changed': false,
        };
    }
    throw StateError('Unexpected RPC $name');
  }

  HandoverAcknowledgementRepository repo([String user = 'user']) =>
      HandoverAcknowledgementRepository(rpc: call, identity: () => user);

  Iterable<Map<String, dynamic>> sent(String name) =>
      calls.where((c) => c.$1 == name).map((c) => c.$2);
}

Future<void> pumpPanel(
  WidgetTester tester,
  FakeHandoverBackend backend,
  HandoverViewer viewer, {
  String subject = donation,
  String? hubId,
  double width = 320,
  double height = 900,
  double textScale = 1,
}) async {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            HandoverAcknowledgementPanel(
              viewer: viewer,
              subjectId: subject,
              hubId: hubId,
              repository: backend.repo(),
            ),
          ],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// Claimed Pickup Details reader for one completed household claim.
class _CompletedClaimReader implements ClaimPickupDetailReader {
  @override
  String? get identity => 'ngo-1';
  @override
  Future<Object?> rpc(String name, {Map<String, dynamic>? params}) async =>
      switch (name) {
        'get_my_claim_cards_v2' => [
          {
            'claim_id': claimA,
            'listing_id': 'listing-1',
            'claim_status': 'COMPLETED',
            'claimed_at': '2026-12-02T01:00:00Z',
            'lease_id': 'lease-1',
            'lease_status': 'COMPLETED',
            'lease_expires_at': '2026-12-02T07:00:00Z',
            'task_status': 'COLLECTED',
            'source_type': 'DIRECT_DONATION',
            'listing_weight_kg': 12,
            'title': 'Rice and canned food',
            'primary_image_path': null,
            'server_now': '2026-12-02T08:00:00Z',
            'lease_is_expired': false,
            'lease_recovery_pending': false,
          },
        ],
        'get_authorized_audit_events' => <Object?>[],
        _ => throw StateError('unexpected $name'),
      };
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('repository', () {
    test('lists rows and sends the viewer role, hub and subject', () async {
      final backend = FakeHandoverBackend([row(canAcknowledge: true)]);
      final rows = await backend.repo().list(
        HandoverViewer.hubAdmin,
        hubId: 'hub',
        subjectId: batchA,
      );
      expect(rows.single.claimId, claimA);
      expect(backend.calls.single.$2, {
        'p_role': 'HUB_ADMIN',
        'p_hub': 'hub',
        'p_subject': batchA,
      });
    });

    test('rejects an unexpected list contract', () async {
      final repo = HandoverAcknowledgementRepository(
        identity: () => 'user',
        rpc: (name, params) async => {'contract': 'other', 'rows': []},
      );
      await expectLater(repo.list(HandoverViewer.donor), throwsFormatException);
    });

    test('an uncertain outcome is retried with the same request ID', () async {
      final backend = FakeHandoverBackend([row(canAcknowledge: true)]);
      backend.failNext = TimeoutException('lost');
      await expectLater(
        backend.repo().acknowledge(claimA, handedOver: true),
        throwsA(isA<TimeoutException>()),
      );
      await backend.repo().acknowledge(claimA, handedOver: true);
      final requests = backend
          .sent('acknowledge_my_handover')
          .map((p) => p['p_request'])
          .toList();
      expect(requests, hasLength(2));
      expect(requests[1], requests[0]);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys().where((k) => k.startsWith('handover_')), isEmpty);
    });

    test('a different answer uses a new request ID', () async {
      final backend = FakeHandoverBackend([row(canAcknowledge: true)]);
      backend.failNext = TimeoutException('lost');
      await expectLater(
        backend.repo().acknowledge(claimA, handedOver: true),
        throwsA(isA<TimeoutException>()),
      );
      await backend.repo().acknowledge(
        claimA,
        handedOver: false,
        reason: 'OTHER',
      );
      final requests = backend
          .sent('acknowledge_my_handover')
          .map((p) => p['p_request'])
          .toList();
      expect(requests[1], isNot(requests[0]));
    });

    test('a definite refusal forgets the saved request', () async {
      final backend = FakeHandoverBackend([row()]);
      backend.failNext = const PostgrestException(
        message: 'HANDOVER_ACK_WINDOW_CLOSED',
        code: 'P0001',
      );
      await expectLater(
        backend.repo().acknowledge(claimA, handedOver: true),
        throwsA(isA<PostgrestException>()),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys().where((k) => k.startsWith('handover_')), isEmpty);
    });

    test('a receipt that claims a custody change is rejected', () async {
      final repo = HandoverAcknowledgementRepository(
        identity: () => 'user',
        rpc: (name, params) async => {
          'contract': 'geolock.handover-acknowledgement.v1',
          'claim_id': params['p_claim'],
          'custody_changed': true,
        },
      );
      await expectLater(
        repo.acknowledge(claimA, handedOver: true),
        throwsFormatException,
      );
    });

    test('the NGO response trims the note and sends null when empty', () async {
      final backend = FakeHandoverBackend([
        row(status: 'DISPUTED', disputeState: 'AWAITING_NGO', reason: 'OTHER'),
      ]);
      await backend.repo().respond(claimA, collected: true, note: '   ');
      expect(
        backend.sent('respond_to_my_handover_dispute').single['p_note'],
        isNull,
      );
    });
  });

  test('only an explicit YES is shown in green', () {
    // An explicit YES (directly or through mutual reconciliation) is the only
    // status with the success colour, the verified icon and the
    // "Handover confirmed" label.
    for (final status in ['CONFIRMED', 'RECONCILED_CONFIRMED']) {
      final style = handoverStatusStyle(status);
      expect(style.label, 'Handover confirmed');
      expect(style.icon, Icons.verified_outlined);
      expect(style.color, GeoTone.success);
    }
    // Everything else must never look like a confirmation.
    final notConfirmed = {
      ('AWAITING_CONFIRMATION', null): (
        'Awaiting confirmation',
        Icons.hourglass_top,
        GeoTone.warning,
      ),
      ('UNACKNOWLEDGED', null): (
        'Not confirmed',
        Icons.help_outline,
        GeoTone.neutral,
      ),
      ('DISPUTED', 'AWAITING_NGO'): (
        'Disputed · Awaiting NGO response',
        Icons.report_problem_outlined,
        GeoTone.danger,
      ),
      ('DISPUTED', 'NGO_MAINTAINS'): (
        'Disputed · Conflicting reports',
        Icons.report_problem_outlined,
        GeoTone.danger,
      ),
      ('DISPUTED', 'NGO_WITHDREW'): (
        'Disputed · Both report no collection',
        Icons.report_problem_outlined,
        GeoTone.danger,
      ),
      ('DISPUTED', 'NGO_NO_RESPONSE'): (
        'Disputed · NGO response period ended',
        Icons.report_problem_outlined,
        GeoTone.danger,
      ),
      ('NOT_REQUESTED', null): (
        'Collected',
        Icons.check_circle_outline,
        GeoTone.neutral,
      ),
    };
    for (final MapEntry(key: (status, dispute), value: expected)
        in notConfirmed.entries) {
      final style = handoverStatusStyle(status, dispute);
      expect(style.label, expected.$1, reason: status);
      expect(style.icon, expected.$2, reason: status);
      expect(style.color, expected.$3, reason: status);
      expect(style.color, isNot(GeoTone.success), reason: status);
      expect(style.icon, isNot(Icons.verified_outlined), reason: status);
      expect(style.label, isNot('Handover confirmed'), reason: status);
    }
  });

  testWidgets('donor confirms a handover at 320 px', (tester) async {
    final backend = FakeHandoverBackend([row(canAcknowledge: true)]);
    await pumpPanel(tester, backend, HandoverViewer.donor);
    expect(find.text('Did you hand over DN-1F0C9A2B?'), findsOneWidget);
    expect(find.text('Awaiting confirmation'), findsOneWidget);
    expect(
      find.textContaining('Hope Foundation reported collecting DN-1F0C9A2B'),
      findsOneWidget,
    );
    final yes = find.byKey(const Key('handover-yes-$claimA'));
    final no = find.byKey(const Key('handover-no-$claimA'));
    // Stacked on a narrow phone: one above the other, full width.
    expect(tester.getTopLeft(no).dy, greaterThan(tester.getTopLeft(yes).dy));
    expect(tester.getSize(yes).height, greaterThanOrEqualTo(48));
    await tester.tap(yes);
    await tester.pumpAndSettle();
    expect(find.text('Confirm handover of DN-1F0C9A2B?'), findsOneWidget);
    await tester.tap(
      find.widgetWithText(FilledButton, 'Yes, handed over').last,
    );
    await tester.pumpAndSettle();
    final sent = backend.sent('acknowledge_my_handover').single;
    expect(sent['p_claim'], claimA);
    expect(sent['p_handed_over'], true);
    expect(sent['p_reason'], isNull);
    expect(find.text('Handover confirmed'), findsOneWidget);
    expect(find.byKey(const Key('handover-yes-$claimA')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('donor records a dispute with a reason', (tester) async {
    final backend = FakeHandoverBackend([row(canAcknowledge: true)]);
    await pumpPanel(tester, backend, HandoverViewer.donor);
    await tester.tap(find.byKey(const Key('handover-no-$claimA')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('handover-dispute-explanation')),
      findsOneWidget,
    );
    final submit = find.byKey(const Key('handover-submit-dispute'));
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    await tester.tap(
      find.byKey(const Key('handover-reason-NGO_DID_NOT_ARRIVE')),
    );
    await tester.pump();
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    final sent = backend.sent('acknowledge_my_handover').single;
    expect(sent['p_handed_over'], false);
    expect(sent['p_reason'], 'NGO_DID_NOT_ARRIVE');
    expect(find.text('Disputed · Awaiting NGO response'), findsOneWidget);
    expect(
      find.text(
        'A dispute does not change the collection or inventory status of '
        'this donation.',
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('hub admin answers each batch separately', (tester) async {
    final backend = FakeHandoverBackend([
      row(claim: claimA, hub: true, batch: batchA, canAcknowledge: true),
      row(claim: claimB, hub: true, batch: batchB, canAcknowledge: true),
    ]);
    await pumpPanel(
      tester,
      backend,
      HandoverViewer.hubAdmin,
      subject: batchA,
      hubId: 'hub',
      width: 400,
    );
    expect(find.text('Did you hand over HB-7E41D003?'), findsOneWidget);
    expect(find.text('Did you hand over HB-9EF19AAC?'), findsOneWidget);
    expect(
      find.textContaining('confirm all', findRichText: true),
      findsNothing,
    );
    await tester.tap(find.byKey(const Key('handover-yes-$claimB')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(FilledButton, 'Yes, handed over').last,
    );
    await tester.pumpAndSettle();
    expect(backend.sent('acknowledge_my_handover').single['p_claim'], claimB);
    expect(find.text('Did you hand over HB-7E41D003?'), findsOneWidget);
    expect(find.text('Handover · HB-9EF19AAC'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('NGO sees the dispute and responds once with a note', (
    tester,
  ) async {
    final backend = FakeHandoverBackend([
      row(
        status: 'DISPUTED',
        disputeState: 'AWAITING_NGO',
        reason: 'ITEMS_STILL_HERE',
        canRespond: true,
      ),
    ]);
    await pumpPanel(tester, backend, HandoverViewer.ngo, subject: claimA);
    expect(find.text('Handover · DN-1F0C9A2B'), findsOneWidget);
    expect(find.text('Disputed · Awaiting NGO response'), findsOneWidget);
    expect(find.text('Not handed over · Items are still here'), findsOneWidget);
    await tester.tap(find.byKey(const Key('handover-collected-$claimA')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('handover-response-note')),
      ' Driver has a photo. ',
    );
    final send = find.byKey(const Key('handover-send-response'));
    await tester.tap(send);
    // A second tap while the dialog is closing must not submit or pop again.
    await tester.tap(send, warnIfMissed: false);
    await tester.pumpAndSettle();
    final sent = backend.sent('respond_to_my_handover_dispute').single;
    expect(sent['p_collected'], true);
    expect(sent['p_note'], 'Driver has a photo.');
    expect(find.text('Disputed · Conflicting reports'), findsOneWidget);
    expect(find.text('Note: Driver has a photo.'), findsOneWidget);
    expect(find.byKey(const Key('handover-collected-$claimA')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('no answer within 24 hours is shown as not confirmed', (
    tester,
  ) async {
    final backend = FakeHandoverBackend([row(status: 'UNACKNOWLEDGED')]);
    await pumpPanel(tester, backend, HandoverViewer.ngo, subject: claimA);
    expect(find.text('Not confirmed'), findsOneWidget);
    expect(
      find.text(
        'No answer was recorded within 24 hours. This is not a confirmation.',
      ),
      findsOneWidget,
    );
    expect(find.text('Handover confirmed'), findsNothing);
    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets('older pickups and backend errors show nothing', (tester) async {
    await pumpPanel(
      tester,
      FakeHandoverBackend([row(status: 'NOT_REQUESTED')]),
      HandoverViewer.donor,
    );
    expect(find.byType(Card), findsNothing);
    final failing = FakeHandoverBackend([row()])
      ..failNext = const PostgrestException(
        message: 'Could not find the function',
        code: 'PGRST202',
      );
    await pumpPanel(tester, failing, HandoverViewer.donor);
    // The panel reloads for the new repository, and the error hides it.
    expect(failing.sent('get_my_handover_acknowledgements'), hasLength(1));
    expect(find.byType(Card), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cancelling or dismissing the NGO response sends nothing', (
    tester,
  ) async {
    final backend = FakeHandoverBackend([
      row(
        status: 'DISPUTED',
        disputeState: 'AWAITING_NGO',
        reason: 'OTHER',
        canRespond: true,
      ),
    ]);
    await pumpPanel(tester, backend, HandoverViewer.ngo, subject: claimA);
    await tester.tap(find.byKey(const Key('handover-not-collected-$claimA')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('handover-response-note')),
      'typed',
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    // Dismissed by tapping outside the dialog while the field has focus.
    await tester.tap(find.byKey(const Key('handover-not-collected-$claimA')));
    await tester.pumpAndSettle();
    await tester.showKeyboard(find.byKey(const Key('handover-response-note')));
    await tester.enterText(
      find.byKey(const Key('handover-response-note')),
      'typed again',
    );
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('handover-response-note')), findsNothing);
    expect(backend.sent('respond_to_my_handover_dispute'), isEmpty);
    expect(
      find.byKey(const Key('handover-not-collected-$claimA')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Claimed Pickup Details shows the handover status of a completed claim',
    (tester) async {
      final backend = FakeHandoverBackend([
        row(
          status: 'DISPUTED',
          disputeState: 'AWAITING_NGO',
          reason: 'NGO_DID_NOT_ARRIVE',
          canRespond: true,
        ),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: ClaimPickupDetailPage(
            claimId: claimA,
            reader: _CompletedClaimReader(),
            referencesLoader: () async => const [],
            handoverRepository: backend.repo('ngo-1'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Handover · DN-1F0C9A2B'), findsOneWidget);
      expect(find.text('Disputed · Awaiting NGO response'), findsOneWidget);
      expect(backend.sent('get_my_handover_acknowledgements').single, {
        'p_role': 'NGO',
        'p_hub': null,
        'p_subject': claimA,
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a refusal is explained in plain language', (tester) async {
    final backend = FakeHandoverBackend([row(canAcknowledge: true)]);
    await pumpPanel(tester, backend, HandoverViewer.donor);
    backend.failNext = const PostgrestException(
      message: 'HANDOVER_ACK_WINDOW_CLOSED',
      code: 'P0001',
    );
    await tester.tap(find.byKey(const Key('handover-yes-$claimA')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(FilledButton, 'Yes, handed over').last,
    );
    await tester.pumpAndSettle();
    expect(
      find.text('The 24-hour confirmation window has ended.'),
      findsOneWidget,
    );
  });

  testWidgets('320 px with text scale 2.0 does not overflow', (tester) async {
    final backend = FakeHandoverBackend([
      row(canAcknowledge: true),
      row(
        claim: claimB,
        status: 'DISPUTED',
        disputeState: 'NGO_MAINTAINS',
        reason: 'PARTIAL_HANDOVER',
        ngoCollected: true,
        ngoNote: 'Driver has a photo of the handover at the gate.',
      ),
    ]);
    await pumpPanel(
      tester,
      backend,
      HandoverViewer.donor,
      height: 2400,
      textScale: 2,
    );
    expect(tester.takeException(), isNull);
    expect(find.text('Did you hand over DN-1F0C9A2B?'), findsOneWidget);
    expect(find.text('Disputed · Conflicting reports'), findsOneWidget);
    expect(jsonEncode(backend.calls.first.$2), contains('DONOR'));
  });

  group('disputed handover presentation', () {
    Future<void> pumpDispute(
      WidgetTester tester,
      HandoverViewer viewer, {
      required String disputeState,
      bool hub = false,
      bool canRespond = false,
      Object? ngoCollected,
      String? ngoNote,
    }) => pumpPanel(
      tester,
      FakeHandoverBackend([
        row(
          hub: hub,
          status: 'DISPUTED',
          disputeState: disputeState,
          reason: 'ITEMS_STILL_HERE',
          canRespond: canRespond,
          ngoCollected: ngoCollected,
          ngoNote: ngoNote,
        ),
      ]),
      viewer,
      subject: hub
          ? batchA
          : (viewer == HandoverViewer.ngo ? claimA : donation),
      hubId: hub ? 'hub' : null,
      width: 400,
      height: 2000,
    );

    void expectSections({required String counterpart, required String ngo}) {
      expect(
        find.text(
          'Handover · ${counterpart.startsWith('Hub') ? 'HB-7E41D003' : 'DN-1F0C9A2B'}',
        ),
        findsOneWidget,
      );
      expect(find.text(counterpart), findsOneWidget);
      expect(find.text(ngo), findsOneWidget);
      expect(find.text('Next action'), findsOneWidget);
      expect(
        find.text('Please contact the system support for further assistance.'),
        findsOneWidget,
      );
      expect(
        handoverSupportMessage,
        'Please contact the system support for further assistance.',
      );
      expect(
        find.textContaining(
          'does not change the collection or inventory status',
        ),
        findsOneWidget,
      );
      // Support is text only: no button.
      expect(
        find.widgetWithText(FilledButton, 'Contact Support'),
        findsNothing,
      );
      expect(find.textContaining('Contact Support'), findsNothing);
    }

    testWidgets('Case A: both report no collection (NGO view)', (tester) async {
      await pumpDispute(
        tester,
        HandoverViewer.ngo,
        disputeState: 'NGO_WITHDREW',
        ngoCollected: false,
        ngoNote: 'Gate was locked.',
      );
      expect(find.text('Disputed · Both report no collection'), findsOneWidget);
      expect(
        find.text('Both parties reported that the items were not collected.'),
        findsOneWidget,
      );
      expectSections(counterpart: 'Donor response', ngo: 'NGO response (you)');
      expect(
        find.text('Not handed over · Items are still here'),
        findsOneWidget,
      );
      expect(find.text('Did not collect the items'), findsOneWidget);
      expect(find.text('Note: Gate was locked.'), findsOneWidget);
      expect(
        find.text('No further action is available in the app.'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('handover-collected-$claimA')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Case B: conflicting reports (donor view)', (tester) async {
      await pumpDispute(
        tester,
        HandoverViewer.donor,
        disputeState: 'NGO_MAINTAINS',
        ngoCollected: true,
        ngoNote: 'Driver has a photo.',
      );
      expect(find.text('Disputed · Conflicting reports'), findsOneWidget);
      expect(
        find.text(
          'The donor reported no handover, but the NGO reported collecting '
          'the items.',
        ),
        findsOneWidget,
      );
      expectSections(
        counterpart: 'Donor response (you)',
        ngo: 'NGO response · Hope Foundation',
      );
      expect(find.text('Collected the items'), findsOneWidget);
      expect(find.text('Note: Driver has a photo.'), findsOneWidget);
      expect(find.byType(FilledButton), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Case B: conflicting reports (Hub Admin view)', (tester) async {
      await pumpDispute(
        tester,
        HandoverViewer.hubAdmin,
        hub: true,
        disputeState: 'NGO_MAINTAINS',
        ngoCollected: true,
      );
      expect(find.text('Disputed · Conflicting reports'), findsOneWidget);
      expect(
        find.text(
          'The Hub Admin reported no handover, but the NGO reported '
          'collecting the items.',
        ),
        findsOneWidget,
      );
      expectSections(
        counterpart: 'Hub Admin response (you)',
        ngo: 'NGO response · Hope Foundation',
      );
      expect(
        find.text(
          'A dispute does not change the collection or inventory status of '
          'this batch.',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('Case C: awaiting NGO response keeps the NGO controls', (
      tester,
    ) async {
      await pumpDispute(
        tester,
        HandoverViewer.ngo,
        disputeState: 'AWAITING_NGO',
        canRespond: true,
      );
      expect(find.text('Disputed · Awaiting NGO response'), findsOneWidget);
      expectSections(counterpart: 'Donor response', ngo: 'NGO response (you)');
      expect(find.textContaining('Awaiting response'), findsOneWidget);
      expect(find.textContaining('Respond once'), findsOneWidget);
      expect(
        find.byKey(const Key('handover-collected-$claimA')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('handover-not-collected-$claimA')),
        findsOneWidget,
      );
      // The support line sits below the response controls.
      expect(
        tester.getTopLeft(find.text(handoverSupportMessage)).dy,
        greaterThan(
          tester
              .getTopLeft(find.byKey(const Key('handover-collected-$claimA')))
              .dy,
        ),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('Case C: the donor waits and has no response controls', (
      tester,
    ) async {
      await pumpDispute(
        tester,
        HandoverViewer.donor,
        disputeState: 'AWAITING_NGO',
      );
      expect(find.text('Disputed · Awaiting NGO response'), findsOneWidget);
      expect(
        find.textContaining('Waiting for Hope Foundation to respond'),
        findsOneWidget,
      );
      expect(find.byType(FilledButton), findsNothing);
      expect(find.byType(OutlinedButton), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Case D: expired NGO response period offers no action', (
      tester,
    ) async {
      await pumpDispute(
        tester,
        HandoverViewer.ngo,
        disputeState: 'NGO_NO_RESPONSE',
      );
      expect(find.text('Disputed · NGO response period ended'), findsOneWidget);
      expect(
        find.text(
          'The NGO did not respond within the 24-hour response period.',
        ),
        findsOneWidget,
      );
      expectSections(counterpart: 'Donor response', ngo: 'NGO response (you)');
      expect(find.text('No response'), findsOneWidget);
      expect(find.textContaining('Response period ended'), findsOneWidget);
      expect(
        find.text(
          'The NGO response period has ended. No further response can be '
          'recorded.',
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('handover-collected-$claimA')), findsNothing);
      expect(
        find.byKey(const Key('handover-not-collected-$claimA')),
        findsNothing,
      );
      expect(find.byType(FilledButton), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('non-disputed states show no support line', (tester) async {
      final backend = FakeHandoverBackend([
        row(claim: claimA, status: 'CONFIRMED'),
        row(claim: claimB, status: 'UNACKNOWLEDGED'),
      ]);
      await pumpPanel(tester, backend, HandoverViewer.ngo, subject: claimA);
      expect(find.text('Handover confirmed'), findsOneWidget);
      expect(find.text('Not confirmed'), findsOneWidget);
      expect(find.text(handoverSupportMessage), findsNothing);
      expect(find.text('Next action'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
