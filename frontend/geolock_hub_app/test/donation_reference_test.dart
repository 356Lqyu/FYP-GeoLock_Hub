import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/donation_pages.dart';
import 'package:geolock_hub_app/donation_reference.dart';
import 'package:geolock_hub_app/location/address_display.dart';

const _donationId = '1f0c9a2b-7d44-4e1a-9c3b-5a6d7e8f9012';
const _batchId = '7e41d003-aa10-4b2c-8d9e-0f1a2b3c4d5e';

void main() {
  group('short references', () {
    test('come from the first eight hex digits of the UUID', () {
      expect(donationReference(_donationId), 'DN-1F0C9A2B');
      expect(hubBatchReference(_batchId), 'HB-7E41D003');
      expect(donationReference(_donationId.toUpperCase()), 'DN-1F0C9A2B');
    });

    test('are not made up for missing or malformed IDs', () {
      expect(donationReference(null), isNull);
      expect(donationReference(''), isNull);
      expect(donationReference('donation-a'), isNull);
      expect(donationReference('1f0c9a2b'), isNull);
    });

    test('a hub listing uses its batch, a direct listing its donation', () {
      expect(
        listingReference({
          'source_type': 'DIRECT_DONATION',
          'donation_id': _donationId,
          'batch_id': null,
        }),
        'DN-1F0C9A2B',
      );
      expect(
        listingReference({
          'source_type': 'HUB_BATCH',
          'donation_id': null,
          'batch_id': _batchId,
        }),
        'HB-7E41D003',
      );
      expect(listingReference({'source_type': 'HUB_BATCH'}), isNull);
    });
  });

  testWidgets('NGO listing cards show the reference as a labelled fact', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: NgoListingCardContent(
            listing: {
              'source_type': 'DIRECT_DONATION',
              'collection_path': 'DIRECT_PICKUP',
              'donation_id': _donationId,
              'listing_weight_kg': 12,
              'listing_created_at': '2026-11-20T02:00:00Z',
            },
            title: 'Rice bags',
            thumbnail: SizedBox(width: 48, height: 48),
          ),
        ),
      ),
    );
    expect(find.text('Reference'), findsOneWidget);
    expect(find.text('DN-1F0C9A2B'), findsOneWidget);
    expect(find.textContaining(_donationId), findsNothing);
  });

  testWidgets('a listing without an ID shows no reference', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: NgoListingCardContent(
            listing: {
              'source_type': 'DIRECT_DONATION',
              'listing_weight_kg': 12,
            },
            title: 'Rice bags',
            thumbnail: SizedBox(width: 48, height: 48),
          ),
        ),
      ),
    );
    expect(find.text('Reference'), findsNothing);
  });

  group('address display lines', () {
    test('a reverse-geocoded address becomes street, area and region', () {
      expect(
        addressDisplayLines(
          '23, 23 Jalan Ampang, Kampung Baru, Kuala Lumpur, '
          'Wilayah Persekutuan Kuala Lumpur, 50450, Malaysia',
        ),
        ['23 Jalan Ampang', 'Kampung Baru, 50450 Kuala Lumpur', 'Malaysia'],
      );
      expect(
        addressDisplayLines(
          'Jalan SS 2/24, SS 2, Petaling Jaya, Selangor, 47300, Malaysia',
        ),
        ['Jalan SS 2/24', '47300 Petaling Jaya', 'Selangor, Malaysia'],
      );
      expect(
        addressDisplayLines('12, Jalan Meru, Klang, Selangor, 41050, Malaysia'),
        ['12, Jalan Meru', '41050 Klang', 'Selangor, Malaysia'],
      );
    });

    test('repeated place names are shown once', () {
      expect(
        addressDisplayLines(
          'Persiaran Perdana, Presint 1, Putrajaya, '
          'Wilayah Persekutuan Putrajaya, 62000, Malaysia',
        ),
        ['Persiaran Perdana', 'Presint 1, 62000 Putrajaya', 'Malaysia'],
      );
      expect(addressDisplayLines('Shah Alam, shah alam, Selangor'), [
        'Shah Alam',
        'Selangor',
      ]);
    });

    test('short and typed addresses stay readable', () {
      expect(addressDisplayLines('Test pickup'), ['Test pickup']);
      expect(addressDisplayLines('Jalan Ampang, Kuala Lumpur'), [
        'Jalan Ampang',
        'Kuala Lumpur',
      ]);
      expect(addressDisplayLines('  ,  '), isEmpty);
    });
  });
  group('claim references', () {
    final cards = [
      {
        'claim_id': 'claim-direct',
        'listing_id': 'listing-1',
        'source_type': 'DIRECT_DONATION',
      },
      {
        'claim_id': 'claim-hub',
        'listing_id': 'listing-2',
        'source_type': 'HUB_BATCH',
      },
      {
        'claim_id': 'claim-other',
        'listing_id': 'listing-3',
        'source_type': 'DIRECT_DONATION',
      },
    ];

    test('adds the donation or batch of a matching own claim', () {
      final merged = mergeClaimReferences(cards, [
        {
          'claim_id': 'claim-direct',
          'listing_id': 'listing-1',
          'source_type': 'DIRECT_DONATION',
          'donation_id': _donationId,
          'batch_id': null,
        },
        {
          'claim_id': 'claim-hub',
          'listing_id': 'listing-2',
          'source_type': 'HUB_BATCH',
          'donation_id': null,
          'batch_id': _batchId,
        },
      ]);
      expect(listingReference(merged[0]), 'DN-1F0C9A2B');
      expect(listingReference(merged[1]), 'HB-7E41D003');
      expect(listingReference(merged[2]), isNull);
      expect(merged[0]['claim_id'], 'claim-direct');
    });

    test('ignores rows for another listing or pickup type', () {
      final merged = mergeClaimReferences(cards, [
        {
          'claim_id': 'claim-direct',
          'listing_id': 'listing-9',
          'source_type': 'DIRECT_DONATION',
          'donation_id': _donationId,
        },
        {
          'claim_id': 'claim-hub',
          'listing_id': 'listing-2',
          'source_type': 'DIRECT_DONATION',
          'donation_id': _donationId,
        },
      ]);
      expect(merged.map(listingReference), everyElement(isNull));
    });

    test('a missing or malformed response leaves the cards unchanged', () {
      expect(mergeClaimReferences(cards, null), same(cards));
      expect(mergeClaimReferences(cards, {'claim_id': 'x'}), same(cards));
      expect(
        mergeClaimReferences(cards, ['not a row']).map(listingReference),
        everyElement(isNull),
      );
    });
  });
}
