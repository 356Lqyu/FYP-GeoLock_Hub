// Short donation / hub-batch references on My Claims and Claimed Pickup Details.
// Offline: injected loaders and reader only.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/claim_pickup_detail_reader.dart';
import 'package:geolock_hub_app/donation_pages.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _donationId = '1f0c9a2b-7d44-4e1a-9c3b-5a6d7e8f9012';
const _batchId = '7e41d003-aa10-4b2c-8d9e-0f1a2b3c4d5e';

Map<String, dynamic> _card(Map<String, dynamic> overrides) => {
  'claim_id': 'claim-1',
  'listing_id': 'listing-1',
  'claim_status': 'ACTIVE',
  'claimed_at': '2026-10-22T01:00:00Z',
  'lease_id': 'lease-1',
  'lease_status': 'ACTIVE',
  'lease_expires_at': '2026-10-22T07:00:00Z',
  'task_status': 'CONFIRMED',
  'source_type': 'DIRECT_DONATION',
  'listing_weight_kg': 12,
  'title': 'Owned claim',
  'primary_image_path': null,
  'server_now': '2026-10-22T01:00:00Z',
  'lease_is_expired': false,
  'lease_recovery_pending': false,
  ...overrides,
};

final _cards = [
  _card({}),
  _card({
    'claim_id': 'claim-2',
    'listing_id': 'listing-2',
    'source_type': 'HUB_BATCH',
    'title': 'Hub claim',
  }),
];

final _references = [
  {
    'claim_id': 'claim-1',
    'listing_id': 'listing-1',
    'source_type': 'DIRECT_DONATION',
    'donation_id': _donationId,
    'batch_id': null,
  },
  {
    'claim_id': 'claim-2',
    'listing_id': 'listing-2',
    'source_type': 'HUB_BATCH',
    'donation_id': null,
    'batch_id': _batchId,
  },
];

class _HistoryReader implements ClaimPickupDetailReader {
  _HistoryReader(this.card);
  final Map<String, dynamic> card;
  final calls = <String>[];
  @override
  String? get identity => 'ngo-1';
  @override
  Future<Object?> rpc(String name, {Map<String, dynamic>? params}) async {
    calls.add(name);
    return switch (name) {
      'get_my_claim_cards_v2' => [card],
      'get_authorized_audit_events' => <Object?>[],
      _ => throw StateError('unexpected $name'),
    };
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('My Claims', () {
    testWidgets('each card shows its donation or hub batch reference', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MyClaimsPage(
            claimsLoader: () async => _cards,
            referencesLoader: () async => _references,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Owned claim'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('claim-reference-claim-1')))
            .data,
        'DN-1F0C9A2B',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('claim-reference-claim-2')))
            .data,
        'HB-7E41D003',
      );
    });

    testWidgets('without the reference read the cards are unchanged', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MyClaimsPage(
            claimsLoader: () async => _cards,
            referencesLoader: () async => throw StateError('not deployed'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Owned claim'), findsOneWidget);
      expect(find.text('Hub claim'), findsOneWidget);
      expect(find.textContaining('DN-'), findsNothing);
      expect(find.textContaining('HB-'), findsNothing);
    });
  });

  group('Claimed Pickup Details', () {
    for (final hub in [false, true]) {
      testWidgets(
        'a ${hub ? 'hub' : 'household'} history claim shows its reference',
        (tester) async {
          final reader = _HistoryReader(
            _card({
              'claim_id': hub ? 'claim-2' : 'claim-1',
              'listing_id': hub ? 'listing-2' : 'listing-1',
              'source_type': hub ? 'HUB_BATCH' : 'DIRECT_DONATION',
              'claim_status': 'RELEASED',
              'lease_status': 'RELEASED',
              'task_status': 'STALE',
            }),
          );
          await tester.pumpWidget(
            MaterialApp(
              home: ClaimPickupDetailPage(
                claimId: hub ? 'claim-2' : 'claim-1',
                reader: reader,
                referencesLoader: () async => _references,
              ),
            ),
          );
          await tester.pumpAndSettle();
          final reference = hub ? 'HB-7E41D003' : 'DN-1F0C9A2B';
          expect(
            tester
                .widget<Text>(find.byKey(const Key('claim-detail-reference')))
                .data,
            reference,
          );
          await tester.scrollUntilVisible(
            find.text(hub ? 'Hub batch reference' : 'Donation reference'),
            200,
          );
          expect(find.text(reference), findsNWidgets(2));
          // The reference comes from its own loader: the history view still
          // makes only its card and audit reads.
          expect(reader.calls, [
            'get_my_claim_cards_v2',
            'get_authorized_audit_events',
          ]);
        },
      );
    }
  });
}
