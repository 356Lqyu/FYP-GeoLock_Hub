// Pickup references in the NGO routing UI match My Claims (HB-/DN-).
// Offline: synthetic data and injected RPCs only.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/donation_reference.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/routing/pickup_identity.dart';
import 'package:geolock_hub_app/routing/proposed_route_view.dart';
import 'proposed_route_view_test.dart' as proposed;
import 'route_details_presentation_test.dart' as fixtures;

const _batchA = '7e41d003-aa10-4b2c-8d9e-0f1a2b3c4d5e';
const _batchB = '9c2f5e11-0b6a-4d7c-8e9f-112233445566';
const _batchC = 'a0b1c2d3-e4f5-4a6b-8c7d-8e9fa0b1c2d3';
const _donation = '1f0c9a2b-7d44-4e1a-9c3b-5a6d7e8f9012';

Map<String, dynamic> _card(String claim, String listing, String type) => {
  'claim_id': claim,
  'listing_id': listing,
  'claim_status': 'ACTIVE',
  'lease_status': 'ACTIVE',
  'source_type': type,
  'title': 'Claim $claim',
};

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('reference rules', () {
    test('hub tasks show their batch, household tasks their donation', () {
      expect(
        pickupReferenceFacts({'source_type': 'HUB_BATCH', 'batch_id': _batchA}),
        {'Batch ref.': 'HB-7E41D003'},
      );
      expect(
        pickupReferenceFacts({
          'source_type': 'DIRECT_DONATION',
          'donation_id': _donation,
        }),
        {'Donation ref.': 'DN-1F0C9A2B'},
      );
      // A hub task never shows a donation reference, even if one is present.
      expect(
        pickupReferenceFacts({
          'source_type': 'HUB_BATCH',
          'donation_id': _donation,
          'listing_id': 'a172c340-1623-469e-8b62-11487c2db902',
        }),
        {'Batch ref.': 'Unavailable', 'Listing ref.': 'LS-A172C340'},
      );
      // Same formatter as My Claims.
      expect(
        pickupReference({'source_type': 'HUB_BATCH', 'batch_id': _batchB}),
        hubBatchReference(_batchB),
      );
      expect(pickupReference({'source_type': 'HUB_BATCH'}), isNull);
      expect(pickupReferenceFacts({}), isEmpty);
    });
  });

  group('repository', () {
    final cards = [
      _card('c1', 'l1', 'HUB_BATCH'),
      _card('c2', 'l2', 'HUB_BATCH'),
      _card('c3', 'l3', 'HUB_BATCH'),
      _card('c4', 'l4', 'DIRECT_DONATION'),
    ];
    final references = [
      {
        'claim_id': 'c1',
        'listing_id': 'l1',
        'source_type': 'HUB_BATCH',
        'batch_id': _batchA,
      },
      {
        'claim_id': 'c2',
        'listing_id': 'l2',
        'source_type': 'HUB_BATCH',
        'batch_id': _batchB,
      },
      {
        'claim_id': 'c3',
        'listing_id': 'l3',
        'source_type': 'HUB_BATCH',
        'batch_id': _batchC,
      },
      {
        'claim_id': 'c4',
        'listing_id': 'l4',
        'source_type': 'DIRECT_DONATION',
        'donation_id': _donation,
      },
    ];

    test(
      'claimed pickups carry the My Claims references; IDs unchanged',
      () async {
        final calls = <String>[];
        final repository = NgoRoutingRepository(
          identity: () => 'ngo',
          readClaimReferences: true,
          rpc: (name, params) async {
            calls.add(name);
            return name == 'get_my_claim_cards_v2' ? cards : references;
          },
        );
        final rows = await repository.claimedPickups();
        expect(calls, ['get_my_claim_cards_v2', 'get_my_claim_references']);
        // Three batches of the same hub keep three distinct references.
        expect(rows.map(pickupReference), [
          'HB-7E41D003',
          'HB-9C2F5E11',
          'HB-A0B1C2D3',
          'DN-1F0C9A2B',
        ]);
        // My Claims merges the same rows with the same function: identical.
        expect(
          mergeClaimReferences(cards, references).map(listingReference),
          rows.map(pickupReference),
        );
        for (final (i, row) in rows.indexed) {
          expect(row['claim_id'], cards[i]['claim_id']);
          expect(row['listing_id'], cards[i]['listing_id']);
        }
      },
    );

    test(
      'a failed or mismatched reference read leaves the cards as they are',
      () async {
        for (final response in <Object? Function()>[
          () => throw StateError('not deployed'),
          () => [
            {
              'claim_id': 'c1',
              'listing_id': 'other',
              'source_type': 'HUB_BATCH',
              'batch_id': _batchA,
            },
            {
              'claim_id': 'c4',
              'listing_id': 'l4',
              'source_type': 'HUB_BATCH',
              'batch_id': _batchA,
            },
          ],
        ]) {
          final repository = NgoRoutingRepository(
            identity: () => 'ngo',
            readClaimReferences: true,
            rpc: (name, params) async =>
                name == 'get_my_claim_cards_v2' ? cards : response(),
          );
          final rows = await repository.claimedPickups();
          expect(rows.map(pickupReference), everyElement(isNull));
          expect(pickupReferenceFacts(rows.first)['Batch ref.'], 'Unavailable');
        }
      },
    );

    test('injected repositories do not read references unless asked', () async {
      final calls = <String>[];
      final repository = NgoRoutingRepository(
        identity: () => 'ngo',
        rpc: (name, params) async {
          calls.add(name);
          return cards;
        },
      );
      await repository.claimedPickups();
      expect(calls, ['get_my_claim_cards_v2']);
    });
  });

  group('Proposed Route Details', () {
    List<Map<String, dynamic>> tasks({
      String t1 = _batchA,
      String t3 = _batchC,
    }) => [
      {
        'task_id': 't1',
        'title': 'Donation 1',
        'source_type': 'HUB_BATCH',
        'batch_id': t1,
      },
      {
        'task_id': 't2',
        'title': 'Donation 2',
        'source_type': 'HUB_BATCH',
        'batch_id': _batchB,
      },
      {
        'task_id': 't3',
        'title': 'Donation 3',
        'source_type': 'HUB_BATCH',
        'batch_id': t3,
      },
    ];
    Widget view(Map<String, dynamic> candidate, List<Map<String, dynamic>> t) =>
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProposedRouteView(
                candidate: candidate,
                fleet: const [],
                tasks: t,
                mapBuilder: (_) => const SizedBox(),
              ),
            ),
          ),
        );

    testWidgets('stops and unserved pickups show their batch references', (
      tester,
    ) async {
      await tester.pumpWidget(view(proposed.candidate(), tasks()));
      await tester.pumpAndSettle();
      expect(find.text('HB-7E41D003'), findsOneWidget); // stop 1 (t1)
      expect(find.text('HB-9C2F5E11'), findsOneWidget); // stop 2 (t2)
      expect(
        find.byKey(const ValueKey('unserved-reference-t3')),
        findsOneWidget,
      );
      expect(
        find.text('Batch ref. HB-A0B1C2D3'),
        findsOneWidget,
      ); // unserved t3
      expect(find.textContaining('LS-'), findsNothing);
      expect(find.textContaining('Ref. t3'), findsNothing);
    });

    testWidgets('switching to another proposal never keeps old references', (
      tester,
    ) async {
      await tester.pumpWidget(view(proposed.candidate(), tasks()));
      await tester.pumpAndSettle();
      final next = {
        ...proposed.candidate(),
        'candidate_id': 'next',
        'snapshot_id': 'snapshot',
      };
      await tester.pumpWidget(
        view(
          next,
          tasks(t1: '11111111-2222-4333-8444-555555555555', t3: _batchB),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('HB-7E41D003'), findsNothing);
      expect(find.text('HB-11111111'), findsOneWidget);
      expect(find.text('Batch ref. HB-9C2F5E11'), findsOneWidget);
    });

    testWidgets('a pickup without a known type or reference says so', (
      tester,
    ) async {
      await tester.pumpWidget(view(proposed.candidate(), proposed.tasks()));
      await tester.pumpAndSettle();
      expect(find.text('Reference unavailable'), findsOneWidget);
    });

    testWidgets('320 px at 130% text: references fit', (tester) async {
      tester.view.physicalSize = const Size(320, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 2400),
            textScaler: TextScaler.linear(1.3),
          ),
          child: view(proposed.candidate(), tasks()),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('HB-7E41D003'), findsOneWidget);
    });
  });

  group('Active Route Details', () {
    const donations = [
      '0a1b2c3d-1111-4222-8333-444455556666',
      '1b2c3d4e-1111-4222-8333-444455556666',
      '2c3d4e5f-1111-4222-8333-444455556666',
    ];

    for (final size in [const Size(1200, 5000), const Size(320, 3200)]) {
      testWidgets(
        'stops show the same DN references as My Claims (${size.width.toInt()} px)',
        (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final data = fixtures.fixture();
          final cards = fixtures.activeClaimCards(data);
          final references = [
            for (final (i, card) in cards.indexed)
              {
                'claim_id': card['claim_id'],
                'listing_id': card['listing_id'],
                'source_type': 'DIRECT_DONATION',
                'donation_id': donations[i],
              },
          ];
          final calls = <(String, Map<String, dynamic>)>[];
          final repository = NgoRoutingRepository(
            identity: () => 'synthetic-ngo',
            readClaimReferences: true,
            rpc: (name, params) async {
              calls.add((name, params));
              return switch (name) {
                'get_my_authorized_route' => data,
                'get_my_claim_cards_v2' => cards,
                'get_my_claim_references' => references,
                'get_claimed_listing_detail' => <String, dynamic>{},
                _ => fail('Unexpected RPC: $name'),
              };
            },
          );
          await tester.pumpWidget(
            MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(size.width < 400 ? 1.3 : 1),
                ),
                child: child!,
              ),
              home: NgoRouteDetailPage(
                routeId: 'synthetic-route',
                repository: repository,
                mapBuilder: (_) => const SizedBox(height: 40),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final myClaims = mergeClaimReferences(
            cards,
            references,
          ).map(listingReference).toList();
          expect(myClaims, ['DN-0A1B2C3D', 'DN-1B2C3D4E', 'DN-2C3D4E5F']);
          for (final reference in myClaims) {
            await tester.scrollUntilVisible(
              find.text(reference!),
              200,
              scrollable: find
                  .descendant(
                    of: find.byType(ListView).first,
                    matching: find.byType(Scrollable),
                  )
                  .first,
            );
            expect(find.text(reference), findsOneWidget);
          }
          expect(find.textContaining('LS-'), findsNothing);
          expect(tester.takeException(), isNull);
          // Route reads still use the original route ID only.
          expect(
            calls
                .where((c) => c.$1 == 'get_my_authorized_route')
                .map((c) => c.$2),
            everyElement({'p_route': 'synthetic-route'}),
          );
        },
      );
    }
  });
}
