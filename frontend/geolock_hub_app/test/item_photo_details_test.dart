// Item-level donation photos in the Donor, NGO and Hub detail views, and the
// unchanged galleries of legacy donations. No network or live database:
// Storage signing fails offline, so thumbnails show their placeholders.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/claim_pickup_detail_reader.dart';
import 'package:geolock_hub_app/donation_pages.dart';
import 'package:geolock_hub_app/hub_admin/hub_admin_controller.dart';
import 'package:geolock_hub_app/hub_admin/hub_donation_detail_page.dart';
import 'package:geolock_hub_app/hub_admin/hub_service.dart';
import 'package:geolock_hub_app/hub_admin/hub_widgets.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Map<String, dynamic> itemRow(
  String donation,
  int position,
  String name, {
  String? photo,
}) => {
  'donation_id': donation,
  'item_id': '$donation-item-$position',
  'item_position': position,
  'item_name': name,
  'category_name': 'Household Essentials',
  'quantity': position,
  'unit_label': 'piece',
  'unit_weight_kg': 1.5,
  'item_condition': 'GOOD',
  'photo_image_id': photo == null ? null : 'img-$donation-$position',
  'photo_path': photo,
  'photo_content_type': photo == null ? null : 'image/jpeg',
};

Finder get itemPhotoThumbnails => find.byWidgetPredicate(
  (widget) =>
      widget is Semantics && widget.properties.label == 'View item photo',
);

class ItemPhotoClaimReader implements ClaimPickupDetailReader {
  ItemPhotoClaimReader({this.batch = false, this.items, this.itemsError});
  final bool batch;
  final List<Map<String, dynamic>>? items;
  final Object? itemsError;
  final calls = <String>[];
  @override
  String get identity => 'ngo';
  @override
  Future<Object?> rpc(String name, {Map<String, dynamic>? params}) async {
    calls.add(name);
    final expiry = DateTime.now()
        .toUtc()
        .add(const Duration(days: 1))
        .toIso8601String();
    final source = batch ? 'HUB_BATCH' : 'DIRECT_DONATION';
    final donations = ['donation-a', if (batch) 'donation-b'];
    switch (name) {
      case 'get_my_claim_cards_v2':
        return [
          {
            'claim_id': 'claim',
            'claim_status': 'ACTIVE',
            'lease_status': 'ACTIVE',
            'lease_id': 'lease',
            'listing_id': 'listing',
            'source_type': source,
            'task_status': 'CONFIRMED',
            'lease_expires_at': expiry,
            'server_now': DateTime.now().toUtc().toIso8601String(),
            'lease_is_expired': false,
            'lease_recovery_pending': false,
          },
        ];
      case 'get_claimed_listing_detail':
        return {
          'claim_id': 'claim',
          'claim_status': 'ACTIVE',
          'source_type': source,
          'donation_ids': donations,
          'lease_status': 'ACTIVE',
          'lease_expires_at': expiry,
          'listing_weight_kg': 10,
        };
      case 'get_claimed_listing_constituents_v2':
        return [
          for (final id in donations)
            {
              'donation_id': id,
              'title': 'Title of $id',
              'donation_status': 'CLAIMED',
              'total_weight_kg': 5,
              'primary_image_path': '$id/item-2.jpg',
              'batch_cover_path': batch ? 'batch/cover.jpg' : null,
            },
        ];
      case 'get_donation_images':
        final id = params!['p_donation'];
        return [
          {'storage_path': '$id/item-2.jpg'},
          {'storage_path': '$id/item-3.jpg'},
        ];
      case 'get_claimed_listing_items':
        if (itemsError != null) throw itemsError!;
        return items;
      case 'get_authorized_audit_events':
        return [];
      default:
        throw StateError('Unexpected read $name');
    }
  }
}

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://localhost:54321',
      publishableKey: 'offline-test-key',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
      ),
      // Signing a photo URL fails offline; thumbnails keep their placeholder.
      httpClient: MockClient((request) async => http.Response('{}', 503)),
    );
  });

  void tallScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(1000, 2600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  group('donor donation details', () {
    Widget page(List<Map<String, dynamic>> items, List<String> images) =>
        MaterialApp(
          home: DonationDetailPage(
            donationId: 'donation-a',
            detailLoader: () async => {
              'title': 'Pantry and school items',
              'description': 'Packed',
              'status': 'AVAILABLE',
              'collection_path': 'DIRECT_PICKUP',
              'items': items,
              'images': [
                for (final path in images) {'storage_path': path},
              ],
            },
          ),
        );

    testWidgets(
      'each item photo is beside its item, with no duplicate gallery',
      (tester) async {
        tallScreen(tester);
        await tester.pumpWidget(
          page(
            [
              itemRow('donation-a', 1, 'Rice'),
              itemRow('donation-a', 2, 'Notebooks', photo: 'a/item-2.jpg'),
              itemRow('donation-a', 3, 'Clothes', photo: 'a/item-3.jpg'),
            ],
            ['a/item-2.jpg', 'a/item-3.jpg'],
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(DonationPhotoCarousel), findsNothing);
        expect(itemPhotoThumbnails, findsNWidgets(2));
        for (final name in ['Rice', 'Notebooks', 'Clothes']) {
          expect(find.text(name), findsOneWidget);
        }
        // The photo sits in the same row as its item.
        final notebookRow = find.ancestor(
          of: find.text('Notebooks'),
          matching: find.byType(Row),
        );
        expect(
          find.descendant(of: notebookRow.first, matching: itemPhotoThumbnails),
          findsOneWidget,
        );
        final riceRow = find.ancestor(
          of: find.text('Rice'),
          matching: find.byType(Row),
        );
        expect(
          find.descendant(of: riceRow.first, matching: itemPhotoThumbnails),
          findsNothing,
        );
      },
    );

    testWidgets('legacy donation keeps its donation-level gallery', (
      tester,
    ) async {
      tallScreen(tester);
      await tester.pumpWidget(
        page(
          [
            {'item_id': 'x', 'item_name': 'Rice', 'photo_path': null},
          ],
          ['legacy/one.jpg', 'legacy/two.jpg'],
        ),
      );
      await tester.pumpAndSettle();
      final carousel = tester.widget<DonationPhotoCarousel>(
        find.byType(DonationPhotoCarousel),
      );
      expect(carousel.paths, ['legacy/one.jpg', 'legacy/two.jpg']);
      expect(itemPhotoThumbnails, findsNothing);
    });

    testWidgets('tapping an item photo opens it larger', (tester) async {
      tallScreen(tester);
      await tester.pumpWidget(
        page(
          [itemRow('donation-a', 1, 'Rice', photo: 'a/item-1.jpg')],
          ['a/item-1.jpg'],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(itemPhotoThumbnails);
      await tester.pumpAndSettle();
      expect(find.text('Item photo'), findsOneWidget);
      expect(
        tester
            .widget<DonationPhotoCarousel>(find.byType(DonationPhotoCarousel))
            .paths,
        ['a/item-1.jpg'],
      );
    });
  });

  group('NGO listing details', () {
    const listing = <String, dynamic>{
      'listing_id': 'listing-1',
      'source_type': 'DIRECT_DONATION',
      'routing_status': 'READY',
      'title': 'Pantry donation',
      'listing_weight_kg': 12,
      'primary_image_path': 'a/item-2.jpg',
    };

    Widget page(List<Map<String, dynamic>> items, List<String> images) =>
        MaterialApp(
          home: NgoListingDetailsPage(
            listing: listing,
            identity: () => 'ngo-a',
            routingLoader: () async => true,
            listingsLoader: () async => [listing],
            detailsLoader: () async => {
              'images': [
                for (final path in images) {'storage_path': path},
              ],
              'items': items,
              'constituents': [
                {
                  'donation_id': 'donation-a',
                  'title': 'Pantry donation',
                  'total_weight_kg': 12,
                  'donation_status': 'AVAILABLE',
                  'donation_description': 'A mix of pantry supplies.',
                  'primary_image_path': images.isEmpty ? null : images.first,
                },
              ],
              'listing_discovered_available': true,
              'progress_status': 'AVAILABLE',
            },
          ),
        );

    testWidgets('authorized items show name, category, quantity, condition '
        'and photo', (tester) async {
      tallScreen(tester);
      await tester.pumpWidget(
        page(
          [
            itemRow('donation-a', 1, 'Rice'),
            itemRow('donation-a', 2, 'Notebooks', photo: 'a/item-2.jpg'),
          ],
          ['a/item-2.jpg'],
        ),
      );
      await tester.pumpAndSettle();
      final overview = find.byKey(const Key('ngo-donation-overview'));
      expect(overview, findsOneWidget);
      expect(find.text('Pantry donation'), findsOneWidget);
      expect(find.text('Total weight'), findsOneWidget);
      expect(find.text('12 kg'), findsOneWidget);
      expect(find.text('A mix of pantry supplies.'), findsOneWidget);
      expect(find.textContaining('Routing:'), findsNothing);
      expect(find.textContaining('A listing appears only'), findsNothing);
      expect(
        tester.getBottomLeft(overview).dy,
        lessThan(tester.getTopLeft(find.text('Items (2)')).dy),
      );
      expect(find.text('Items (2)'), findsOneWidget);
      expect(find.text('Rice'), findsOneWidget);
      expect(find.text('Notebooks'), findsOneWidget);
      // Each item shows labelled fields instead of one "·"-joined line.
      final notebooks = find.byKey(
        const ValueKey('donation-item-donation-a-item-2'),
      );
      expect(notebooks, findsOneWidget);
      for (final text in [
        'Notebooks',
        'Category',
        'Household Essentials',
        'Quantity',
        '2',
        'Condition',
        'Good',
        'Unit weight',
        '1.5 kg',
      ]) {
        expect(
          find.descendant(of: notebooks, matching: find.text(text)),
          findsOneWidget,
          reason: text,
        );
      }
      expect(find.textContaining('· Qty'), findsNothing);
      expect(find.text('Category'), findsNWidgets(2));
      expect(itemPhotoThumbnails, findsOneWidget);
      expect(find.byType(DonationPhotoCarousel), findsNothing);
    });

    testWidgets('legacy listing keeps its gallery and shows no item photos', (
      tester,
    ) async {
      tallScreen(tester);
      await tester.pumpWidget(page([], ['legacy/one.jpg']));
      await tester.pumpAndSettle();
      expect(find.textContaining('Items ('), findsNothing);
      expect(
        tester
            .widget<DonationPhotoCarousel>(find.byType(DonationPhotoCarousel))
            .paths,
        contains('legacy/one.jpg'),
      );
    });
  });

  group('NGO hub batch listing details', () {
    const a = 'aaaaaaaa-0000-0000-0000-000000000000';
    const b = 'bbbbbbbb-0000-0000-0000-000000000000';
    const listing = {
      'listing_id': 'batch-listing',
      'batch_id': 'cccccccc-0000-0000-0000-000000000000',
      'source_type': 'HUB_BATCH',
      'routing_status': 'READY',
      'title': 'Community Hub Batch',
      'listing_weight_kg': 15,
      'distance_m': 1800,
      'primary_image_path': 'batch/cover.jpg',
    };

    Widget page({
      bool twoDonations = false,
      List<Map<String, dynamic>>? items,
      Future<List<Map<String, dynamic>>> Function(String)? photosLoader,
      Future<String> Function(String)? photoUrlResolver,
      double textScale = 1,
    }) => MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: NgoListingDetailsPage(
        listing: listing,
        identity: () => 'ngo-a',
        routingLoader: () async => true,
        listingsLoader: () async => [listing],
        detailsLoader: () async => {
          'images': [
            {'storage_path': 'batch/cover.jpg'},
          ],
          'items': items,
          'constituents': [
            {
              'donation_id': a,
              'title': 'Pantry essentials',
              'total_weight_kg': 11,
              'donation_description': 'Sealed food and pantry supplies.',
            },
            if (twoDonations)
              {
                'donation_id': b,
                'title': 'School supplies',
                'total_weight_kg': 4,
                'donation_description': 'Packed for school pickup.',
              },
          ],
          'listing_discovered_available': true,
          'progress_status': 'PUBLISHED',
        },
        donationPhotosLoader: photosLoader ?? (_) async => [],
        photoUrlResolver: photoUrlResolver,
      ),
    );

    Finder card(String title) => find.ancestor(
      of: find.text(title),
      matching: find.byType(ExpansionTile),
    );

    Finder inside(String title, Finder content) =>
        find.descendant(of: card(title), matching: content);

    Future<void> toggle(WidgetTester tester, String title) async {
      await tester.ensureVisible(find.text(title));
      await tester.pump();
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
    }

    testWidgets('one donation groups multiple items under one header', (
      tester,
    ) async {
      tallScreen(tester);
      await tester.pumpWidget(
        page(items: [itemRow(a, 1, 'Rice'), itemRow(a, 2, 'Beans')]),
      );
      await tester.pumpAndSettle();
      expect(find.text('Donation overview'), findsOneWidget);
      expect(find.text('Community Hub Batch'), findsOneWidget);
      expect(find.text('Published'), findsOneWidget);
      expect(find.text('15 kg'), findsOneWidget);
      expect(find.text('Pickup type'), findsOneWidget);
      expect(find.text('Road distance'), findsOneWidget);
      expect(find.text('HB-CCCCCCCC'), findsOneWidget);
      expect(find.text('Donations in this batch (1)'), findsOneWidget);
      expect(find.text('DN-AAAAAAAA'), findsOneWidget);
      expect(find.text('11 kg · 2 items'), findsOneWidget);
      expect(find.text('Rice'), findsNothing);
      expect(find.text('Sealed food and pantry supplies.'), findsNothing);

      await toggle(tester, 'Pantry essentials');
      expect(find.text('Items in this donation (2)'), findsOneWidget);
      expect(find.text('Sealed food and pantry supplies.'), findsOneWidget);
      expect(find.text('Items (2)'), findsNothing);
      expect(find.text('Pantry essentials'), findsOneWidget);
      expect(find.text('DN-AAAAAAAA'), findsOneWidget);
      expect(find.text('Rice'), findsOneWidget);
      expect(find.text('Beans'), findsOneWidget);
      expect(find.text('1.5 kg'), findsNWidgets(2));
      expect(find.byType(DonationPhotoCarousel), findsNothing);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Claim listing'),
            )
            .onPressed,
        isNotNull,
      );
    });

    testWidgets('multiple donations expand independently and keep item and '
        'photo ownership at 320 px', (tester) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final photoRequests = <String>[];
      final signedPaths = <String>{};
      Widget build(double scale) => page(
        twoDonations: true,
        textScale: scale,
        items: [
          itemRow(b, 1, 'Exercise books'),
          itemRow(a, 1, 'Unopened long-grain rice', photo: 'a/item.jpg'),
          itemRow(a, 2, 'Beans'),
        ],
        photosLoader: (id) async {
          photoRequests.add(id);
          if (id == b) return [];
          return [
            {'image_id': 'a-donation', 'storage_path': 'a/donation.jpg'},
            {'image_id': 'img-$a-1', 'storage_path': 'a/item-alias.jpg'},
            {'storage_path': 'a/item.jpg'},
          ];
        },
        photoUrlResolver: (path) async {
          signedPaths.add(path);
          throw const StorageException('offline', statusCode: '503');
        },
      );
      await tester.pumpWidget(build(1));
      await tester.pumpAndSettle();
      expect(find.text('Donations in this batch (2)'), findsOneWidget);
      expect(find.text('DN-BBBBBBBB'), findsOneWidget);
      expect(find.text('4 kg · 1 item'), findsOneWidget);
      expect(photoRequests, isEmpty);

      await toggle(tester, 'Pantry essentials');
      await toggle(tester, 'School supplies');
      expect(photoRequests, [a, b]);
      expect(find.text('Items in this donation (2)'), findsOneWidget);
      expect(find.text('Items in this donation (1)'), findsOneWidget);
      expect(inside('Pantry essentials', find.text('Beans')), findsOneWidget);
      expect(
        inside('Pantry essentials', find.text('Exercise books')),
        findsNothing,
      );
      expect(
        inside('School supplies', find.text('Exercise books')),
        findsOneWidget,
      );
      expect(inside('School supplies', find.text('Beans')), findsNothing);
      expect(
        tester
            .widget<DonationPhotoCarousel>(find.byType(DonationPhotoCarousel))
            .paths,
        ['a/donation.jpg'],
      );
      expect(
        inside('School supplies', find.byType(DonationPhotoCarousel)),
        findsNothing,
      );
      expect(signedPaths, {'a/donation.jpg', 'a/item.jpg'});
      expect(find.byIcon(Icons.image_not_supported_outlined), findsOneWidget);
      expect(itemPhotoThumbnails, findsOneWidget);
      expect(
        find.descendant(
          of: itemPhotoThumbnails,
          matching: find.byIcon(Icons.inventory_2_outlined),
        ),
        findsOneWidget,
      );

      await tester.pumpWidget(build(1.2));
      await tester.pumpAndSettle();
      expect(photoRequests, [a, b]);
      expect(find.text('Beans'), findsOneWidget);
      expect(find.text('Exercise books'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await toggle(tester, 'Pantry essentials');
      expect(find.text('Beans'), findsNothing);
      expect(find.text('Exercise books'), findsOneWidget);
    });

    testWidgets('unavailable item metadata keeps the donation visible and '
        'does not show an unclassified gallery', (tester) async {
      tallScreen(tester);
      var photoRequests = 0;
      await tester.pumpWidget(
        page(
          photosLoader: (_) async {
            photoRequests++;
            return [];
          },
        ),
      );
      await tester.pumpAndSettle();
      await toggle(tester, 'Pantry essentials');
      expect(find.text('Sealed food and pantry supplies.'), findsOneWidget);
      expect(find.text('11 kg · Items unavailable'), findsOneWidget);
      expect(find.byType(DonationPhotoCarousel), findsNothing);
      expect(photoRequests, 0);
    });
  });

  group('NGO claim details', () {
    Future<void> open(WidgetTester tester, ItemPhotoClaimReader reader) async {
      tallScreen(tester);
      await tester.pumpWidget(
        MaterialApp(
          home: ClaimPickupDetailPage(
            claimId: 'claim',
            reader: reader,
            photoUrlResolver: (path) async =>
                throw const StorageException('offline', statusCode: '503'),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'direct claim shows item photos instead of a duplicate gallery',
      (tester) async {
        final reader = ItemPhotoClaimReader(
          items: [
            itemRow('donation-a', 1, 'Rice'),
            itemRow(
              'donation-a',
              2,
              'Notebooks',
              photo: 'donation-a/item-2.jpg',
            ),
            itemRow('donation-a', 3, 'Clothes', photo: 'donation-a/item-3.jpg'),
          ],
        );
        await open(tester, reader);
        expect(reader.calls, contains('get_claimed_listing_items'));
        await tester.scrollUntilVisible(
          find.text('Items (3)'),
          300,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.byType(DonationPhotoCarousel), findsNothing);
        expect(itemPhotoThumbnails, findsNWidgets(2));
        expect(find.text('Clothes'), findsOneWidget);
      },
    );

    testWidgets('batch claim groups item thumbnails under their donation', (
      tester,
    ) async {
      final reader = ItemPhotoClaimReader(
        batch: true,
        items: [
          itemRow('donation-a', 1, 'Rice'),
          itemRow('donation-a', 2, 'Notebooks', photo: 'donation-a/item-2.jpg'),
          itemRow('donation-a', 3, 'Clothes', photo: 'donation-a/item-3.jpg'),
          itemRow('donation-b', 1, 'Soap', photo: 'donation-b/item-2.jpg'),
          itemRow('donation-b', 2, 'Towels', photo: 'donation-b/item-3.jpg'),
        ],
      );
      await open(tester, reader);
      expect(find.text('Donations in this batch (2)'), findsOneWidget);
      expect(find.text('Donation photos and summary'), findsNothing);
      expect(find.text('Whole donations in this batch'), findsNothing);
      expect(find.text('Items (5)'), findsNothing);
      expect(find.text('5 kg · 3 items'), findsOneWidget);
      expect(find.text('5 kg · 2 items'), findsOneWidget);
      expect(itemPhotoThumbnails, findsNothing);
      expect(reader.calls, isNot(contains('get_donation_images')));

      final a = find.text('Title of donation-a');
      final b = find.text('Title of donation-b');
      for (final title in [a, b]) {
        await tester.ensureVisible(title);
        await tester.pump();
        await tester.tap(title);
        await tester.pumpAndSettle();
      }
      final first = find.ancestor(of: a, matching: find.byType(ExpansionTile));
      final second = find.ancestor(of: b, matching: find.byType(ExpansionTile));
      expect(
        find.descendant(of: first, matching: find.text('Rice')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: first, matching: find.text('Soap')),
        findsNothing,
      );
      expect(
        find.descendant(of: second, matching: find.text('Soap')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: second, matching: find.text('Rice')),
        findsNothing,
      );
      expect(find.text('Items in this donation (3)'), findsOneWidget);
      expect(find.text('Items in this donation (2)'), findsOneWidget);
      expect(itemPhotoThumbnails, findsNWidgets(4));
      expect(find.byType(DonationPhotoCarousel), findsNothing);
    });

    testWidgets('a failed item read shows unavailable without a cover', (
      tester,
    ) async {
      final reader = ItemPhotoClaimReader(
        itemsError: const PostgrestException(message: 'not deployed'),
      );
      await open(tester, reader);
      await tester.scrollUntilVisible(
        find.text('Items unavailable'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Items unavailable'), findsOneWidget);
      expect(find.byType(DonationPhotoCarousel), findsNothing);
      expect(reader.calls, isNot(contains('get_donation_images')));
    });
  });

  group('hub donation details', () {
    final controller = HubAdminController(
      HubSummary.fromRow(const {'hub_id': 'hub-a', 'hub_name': 'Hub A'}),
    );
    Map<String, dynamic> detail() => {
      'donation_id': 'donation-a',
      'title': 'Pantry donation',
      'total_weight_kg': 4.5,
      'items': [
        {
          'item_name': 'Rice',
          'category': 'Food',
          'item_condition': 'GOOD',
          'quantity': 1,
          'unit_label': 'bag',
          'unit_weight_kg': 4.5,
        },
      ],
      'image_paths': ['a/item-2.jpg', 'a/item-3.jpg'],
    };
    Iterable<HubPhoto> photos(WidgetTester tester) =>
        tester.widgetList<HubPhoto>(find.byType(HubPhoto));

    testWidgets('each item shows its own photo and the strip is hidden', (
      tester,
    ) async {
      tallScreen(tester);
      await tester.pumpWidget(
        MaterialApp(
          home: HubDonationDetailPage(
            controller: controller,
            donationId: 'donation-a',
            detailLoader: () async => detail(),
            itemsLoader: () async => [
              itemRow('donation-a', 1, 'Rice'),
              itemRow('donation-a', 2, 'Notebooks', photo: 'a/item-2.jpg'),
              itemRow('donation-a', 3, 'Clothes', photo: 'a/item-3.jpg'),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Items (3)'), findsOneWidget);
      expect(find.text('Notebooks'), findsOneWidget);
      expect(
        [for (final photo in photos(tester)) (photo.path, photo.size)],
        [('a/item-2.jpg', 56.0), ('a/item-3.jpg', 56.0)],
      );
    });

    testWidgets('a lapsed booking withholds paths but still hides the strip', (
      tester,
    ) async {
      tallScreen(tester);
      await tester.pumpWidget(
        MaterialApp(
          home: HubDonationDetailPage(
            controller: controller,
            donationId: 'donation-a',
            detailLoader: () async => detail(),
            itemsLoader: () async => [
              {
                ...itemRow('donation-a', 1, 'Rice'),
                'photo_image_id': 'img-1',
                'photo_path': null,
              },
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(photos(tester), isEmpty);
      expect(find.text('Rice'), findsOneWidget);
    });

    for (final legacyCase in ['no item photos', 'item read fails']) {
      testWidgets('legacy donation keeps the photo strip ($legacyCase)', (
        tester,
      ) async {
        tallScreen(tester);
        await tester.pumpWidget(
          MaterialApp(
            home: HubDonationDetailPage(
              controller: controller,
              donationId: 'donation-a',
              detailLoader: () async => detail(),
              itemsLoader: () async => legacyCase == 'item read fails'
                  ? throw const PostgrestException(message: 'not deployed')
                  : [itemRow('donation-a', 1, 'Rice')],
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          [for (final photo in photos(tester)) (photo.path, photo.size)],
          [('a/item-2.jpg', 180.0), ('a/item-3.jpg', 180.0)],
        );
        expect(find.text('Rice'), findsOneWidget);
      });
    }
  });
}
