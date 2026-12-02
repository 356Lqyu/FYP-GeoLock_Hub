// Reconciliation history visibility (G1 NGO access, G3 donor wording).
// Offline only: injected reader and coordination transport; no backend.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:geolock_hub_app/claim_pickup_detail_reader.dart';
import 'package:geolock_hub_app/donation_pages.dart';
import 'package:geolock_hub_app/routing/claim_coordination.dart';
import 'package:geolock_hub_app/routing/reconciliation_status.dart';

const ngoA = 'ngo-a';
const ngoB = 'ngo-b';
const claimA = 'claim-a-released';
const claimB = 'claim-b-completed';
const donationId = '1f0c9a2b-7d44-4e1a-9c3b-5a6d7e8f9012';

Map<String, dynamic> card(String claim, String status, {String? task}) => {
  'claim_id': claim,
  'listing_id': 'listing-1',
  'claim_status': status,
  'claimed_at': '2026-12-01T01:00:00Z',
  'lease_id': 'lease-$claim',
  'lease_status': status,
  'lease_expires_at': '2026-12-01T07:00:00Z',
  'task_status': task ?? (status == 'COMPLETED' ? 'COLLECTED' : 'STALE'),
  'source_type': 'DIRECT_DONATION',
  'listing_weight_kg': 12,
  'title': 'Rice and canned food',
  'primary_image_path': null,
  'server_now': '2026-12-02T08:00:00Z',
  'lease_is_expired': false,
  'lease_recovery_pending': false,
};

Map<String, dynamic> resolvedCase(
  String claim, {
  String status = 'RESOLVED_RELEASED',
}) => {
  'contract': 'geolock.claim-coordination.v2',
  'claim_id': claim,
  'case_id': 'case-$claim',
  'case_status': status,
  'evidence_round': 1,
  'evidence_version': 3,
  'blocker': null,
  'can_submit': false,
  'can_resolve': false,
  'can_request_review': false,
  'can_accept_review': false,
  'review_waiting': false,
  'origin': null,
  'statements': [
    {'round': 1, 'participant': 'NGO', 'handover_confirmed': false},
    {'round': 1, 'participant': 'Source', 'handover_confirmed': false},
  ],
};

/// The signed-in NGO's own claim cards, like get_my_claim_cards_v2.
class OwnCardsReader implements ClaimPickupDetailReader {
  OwnCardsReader(this.user, this.cards);
  final String user;
  final List<Map<String, dynamic>> cards;
  @override
  String? get identity => user;
  @override
  Future<Object?> rpc(String name, {Map<String, dynamic>? params}) async =>
      switch (name) {
        'get_my_claim_cards_v2' => cards,
        'get_authorized_audit_events' => <Object?>[],
        _ => throw StateError('unexpected $name'),
      };
}

/// Backend authorization stand-in: a case is readable only by its own claim's
/// NGO (routing_private.reconciliation_participant).
class FakeCoordination {
  FakeCoordination(this.user, this.cases, this.owners);
  final String user;
  final Map<String, Map<String, dynamic>> cases;
  final Map<String, String> owners;
  final reads = <String>[];

  ClaimCoordinationRepository get repo => ClaimCoordinationRepository(
    identity: () => user,
    rpc: (name, params) async {
      expect(name, 'get_my_claim_coordination');
      final claim = params['p_claim'] as String;
      reads.add(claim);
      if (owners[claim] != user) {
        throw const PostgrestException(
          message: 'RECONCILIATION_PARTICIPANT_ONLY',
          code: 'P0001',
        );
      }
      final row = cases[claim];
      if (row == null) {
        throw const PostgrestException(
          message: 'query returned no rows',
          code: 'P0002',
        );
      }
      return row;
    },
  );
}

Future<void> pumpDetail(
  WidgetTester tester, {
  required String user,
  required String claimId,
  required List<Map<String, dynamic>> cards,
  required FakeCoordination coordination,
}) async {
  tester.view.physicalSize = const Size(400, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: ClaimPickupDetailPage(
        claimId: claimId,
        reader: OwnCardsReader(user, cards),
        referencesLoader: () async => [
          for (final c in cards)
            {
              'claim_id': c['claim_id'],
              'listing_id': c['listing_id'],
              'source_type': 'DIRECT_DONATION',
              'donation_id': donationId,
              'batch_id': null,
            },
        ],
        coordinationRepository: coordination.repo,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

final historyButton = find.byKey(
  const Key('claim-detail-view-resolved-reconciliation'),
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('G1 NGO reconciliation history', () {
    testWidgets(
      'NGO A opens its own resolved case for its released claim (read only)',
      (tester) async {
        // NGO B has since claimed the same donation; NGO A's case is unaffected.
        final coordination = FakeCoordination(
          ngoA,
          {claimA: resolvedCase(claimA)},
          {claimA: ngoA, claimB: ngoB},
        );
        await pumpDetail(
          tester,
          user: ngoA,
          claimId: claimA,
          cards: [card(claimA, 'RELEASED')],
          coordination: coordination,
        );
        expect(historyButton, findsOneWidget);
        expect(find.text('Resolved — released. Read only.'), findsOneWidget);
        expect(coordination.reads, [claimA]);
        await tester.ensureVisible(historyButton);
        await tester.tap(historyButton);
        await tester.pumpAndSettle();
        expect(find.byType(ClaimReconciliationPage), findsOneWidget);
        expect(find.text(GeoLockStatusText.resolvedReleased), findsWidgets);
        // Resolved: no statement, resolve or review action is offered.
        expect(find.widgetWithText(FilledButton, 'Handover'), findsNothing);
        expect(find.widgetWithText(OutlinedButton, 'Handover'), findsNothing);
        expect(
          find.widgetWithText(OutlinedButton, 'No Handover'),
          findsNothing,
        );
        expect(find.textContaining('Resolve Matching'), findsNothing);
        expect(coordination.reads, everyElement(claimA));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a released claim without a reconciliation case shows no button',
      (tester) async {
        final coordination = FakeCoordination(ngoA, {}, {claimA: ngoA});
        await pumpDetail(
          tester,
          user: ngoA,
          claimId: claimA,
          cards: [card(claimA, 'RELEASED')],
          coordination: coordination,
        );
        expect(coordination.reads, [claimA]);
        expect(historyButton, findsNothing);
        expect(
          find.byKey(const Key('claim-detail-history-reconciliation')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'NGO B on its later successful claim sees no case and never reads NGO A',
      (tester) async {
        final coordination = FakeCoordination(
          ngoB,
          {claimA: resolvedCase(claimA)},
          {claimA: ngoA, claimB: ngoB},
        );
        await pumpDetail(
          tester,
          user: ngoB,
          claimId: claimB,
          cards: [card(claimB, 'COMPLETED')],
          coordination: coordination,
        );
        expect(coordination.reads, [claimB]);
        expect(historyButton, findsNothing);
        expect(find.textContaining('Resolved — released'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('NGO B cannot open NGO A\'s claim or its private case', (
      tester,
    ) async {
      final coordination = FakeCoordination(
        ngoB,
        {claimA: resolvedCase(claimA)},
        {claimA: ngoA, claimB: ngoB},
      );
      // NGO B's own cards do not include NGO A's claim.
      await pumpDetail(
        tester,
        user: ngoB,
        claimId: claimA,
        cards: [card(claimB, 'COMPLETED')],
        coordination: coordination,
      );
      expect(find.textContaining('temporarily unavailable'), findsOneWidget);
      expect(coordination.reads, isEmpty);
      expect(historyButton, findsNothing);
      // And the case read itself is refused by the backend for NGO B.
      await expectLater(
        coordination.repo.read(claimA),
        throwsA(isA<PostgrestException>()),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('an active claim does not read reconciliation history', (
      tester,
    ) async {
      final coordination = FakeCoordination(ngoA, {}, {claimA: ngoA});
      await pumpDetail(
        tester,
        user: ngoA,
        claimId: claimA,
        cards: [
          {
            ...card(claimA, 'ACTIVE', task: 'CONFIRMED'),
            'lease_expires_at': '2026-12-02T12:00:00Z',
          },
        ],
        coordination: coordination,
      );
      expect(coordination.reads, isEmpty);
      expect(historyButton, findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('G3 donor wording', () {
    test('only an earlier released claim gets the earlier-claim label', () {
      expect(
        donorEarlierClaimLabel(resolvedCase(claimA), viewerRole: 'DONOR'),
        'Earlier claim — resolved without collection',
      );
      expect(
        donorEarlierClaimLabel(
          resolvedCase(claimA, status: 'RESOLVED_COLLECTED'),
          viewerRole: 'DONOR',
        ),
        isNull,
      );
      expect(
        donorEarlierClaimLabel({
          ...resolvedCase(claimA),
          'case_status': 'OPEN',
        }, viewerRole: 'DONOR'),
        isNull,
      );
      expect(
        donorEarlierClaimLabel(resolvedCase(claimA), viewerRole: 'NGO'),
        isNull,
      );
    });

    testWidgets(
      'Donation Details: an earlier released case after a later successful claim',
      (tester) async {
        // Only the earlier claim has a case; the later collected claim has none.
        final repo = ClaimCoordinationRepository(
          identity: () => 'donor',
          rpc: (name, params) async => {
            'donation_id': donationId,
            'contexts': [resolvedCase(claimA)],
          },
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ReconciliationLink(
                donationId: donationId,
                viewerRole: 'DONOR',
                sourceType: 'DIRECT_DONATION',
                repository: repo,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<Text>(find.byKey(const Key('reconciliation-link-title')))
              .data,
          'Earlier claim — resolved without collection',
        );
        expect(find.text(donorEarlierClaimDetail), findsOneWidget);
        expect(
          find.textContaining('does not describe any later claim'),
          findsOneWidget,
        );
        // Nothing suggests the donation's current (later) pickup failed.
        expect(find.textContaining('unsuccessful'), findsNothing);
        expect(
          find.text(
            'No further action. The claim was released without handover.',
          ),
          findsNothing,
        );
        expect(find.byKey(const Key('open-reconciliation')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('Donation Details: an open case keeps the normal title', (
      tester,
    ) async {
      final repo = ClaimCoordinationRepository(
        identity: () => 'donor',
        rpc: (name, params) async => {
          'donation_id': donationId,
          'contexts': [
            {
              ...resolvedCase(claimB),
              'case_status': 'OPEN',
              'blocker': 'AWAITING_COUNTERPART',
              'can_submit': true,
            },
            resolvedCase(claimA),
          ],
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ReconciliationLink(
              donationId: donationId,
              viewerRole: 'DONOR',
              sourceType: 'DIRECT_DONATION',
              repository: repo,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Text>(find.byKey(const Key('reconciliation-link-title')))
            .data,
        'Handover reconciliation',
      );
      expect(find.text('2 cases for this donation'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'donor case list labels the earlier released claim, not a collected one',
      (tester) async {
        tester.view.physicalSize = const Size(400, 2400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final repo = ClaimCoordinationRepository(
          identity: () => 'donor',
          rpc: (name, params) async => {
            'donation_id': donationId,
            'contexts': [
              resolvedCase(claimA),
              resolvedCase(claimB, status: 'RESOLVED_COLLECTED'),
            ],
          },
        );
        await tester.pumpWidget(
          MaterialApp(
            home: ClaimReconciliationPage(
              donationId: donationId,
              viewerRole: 'DONOR',
              sourceType: 'DIRECT_DONATION',
              repository: repo,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('earlier-claim-$claimA')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('earlier-claim-$claimB')),
          findsNothing,
        );
        expect(
          find.text('Earlier claim — resolved without collection'),
          findsOneWidget,
        );
        expect(
          find.widgetWithText(OutlinedButton, 'No Handover'),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}
