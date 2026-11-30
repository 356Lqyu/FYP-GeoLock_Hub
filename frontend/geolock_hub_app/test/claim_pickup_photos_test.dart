import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/claim_pickup_detail_reader.dart';
import 'package:geolock_hub_app/donation_pages.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Exercise successful image decoding without contacting Storage or a network.
class PhotoHttpClient implements HttpClient {
  @override
  Future<HttpClientRequest> getUrl(Uri url) async => PhotoRequest(
    url.path.startsWith('/expired/')
        ? 403
        : url.path.startsWith('/missing/')
        ? 404
        : 200,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class PhotoRequest implements HttpClientRequest {
  PhotoRequest(this.status);
  final int status;
  @override
  Future<HttpClientResponse> close() async => PhotoResponse(status);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class PhotoResponse extends Stream<List<int>> implements HttpClientResponse {
  PhotoResponse(this.statusCode);
  final bytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII=',
  );
  @override
  final int statusCode;
  @override
  int get contentLength => bytes.length;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(bytes).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const batchDonationA = 'aaaaaaaa-0000-0000-0000-000000000000';
const batchDonationB = 'bbbbbbbb-0000-0000-0000-000000000000';

class PhotoReader implements ClaimPickupDetailReader {
  PhotoReader({
    this.batch = false,
    this.paths = true,
    this.photoError,
    this.items = const [],
  });
  final bool batch, paths;
  final Object? photoError;
  final List<Map<String, dynamic>> items;
  final photoIds = <String>[];
  @override
  String get identity => 'ngo';
  @override
  Future<Object?> rpc(String name, {Map<String, dynamic>? params}) async {
    final expiry = DateTime.now()
        .toUtc()
        .add(const Duration(days: 1))
        .toIso8601String();
    final source = batch ? 'HUB_BATCH' : 'DIRECT_DONATION';
    final ids = batch ? [batchDonationA, batchDonationB] : ['donation-a'];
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
          'donation_ids': ids,
          'lease_status': 'ACTIVE',
          'lease_expires_at': expiry,
          'listing_weight_kg': 10,
        };
      case 'get_claimed_listing_constituents_v2':
        expect(params, {'p_claim': 'claim'});
        return [
          for (final (index, id) in ids.indexed)
            {
              'donation_id': id,
              'title': index == 0 ? 'donation-a' : 'donation-b',
              'donation_description': index == 0
                  ? 'Saved description for donation-a'
                  : 'Saved description for donation-b',
              'donation_status': 'CLAIMED',
              'total_weight_kg': 5,
              'primary_image_path': paths ? '$id/cover.jpg' : null,
              'batch_cover_path': batch && paths ? 'batch/cover.jpg' : null,
            },
        ];
      case 'get_donation_images':
        photoIds.add(params!['p_donation'] as String);
        if (photoError != null) throw photoError!;
        return paths
            ? [
                {
                  'image_id': 'cover-id',
                  'storage_path': '${params['p_donation']}/cover.jpg',
                },
                {
                  'image_id': 'second-id',
                  'storage_path': '${params['p_donation']}/second.jpg',
                },
              ]
            : [];
      case 'get_claimed_listing_items':
        return items;
      case 'get_authorized_audit_events':
        return [];
      default:
        throw StateError('Unexpected read $name');
    }
  }
}

Future<void> openPhotos(
  WidgetTester t,
  PhotoReader reader, {
  Future<String> Function(String)? resolver,
}) async {
  t.view.physicalSize = const Size(320, 2600);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(1.3)),
        child: child!,
      ),
      home: ClaimPickupDetailPage(
        claimId: 'claim',
        reader: reader,
        photoUrlResolver:
            resolver ?? (path) async => 'https://example.invalid/$path',
      ),
    ),
  );
  await t.pumpAndSettle();
  if (reader.batch) {
    expect(find.byType(DonationPhotoCarousel), findsNothing);
    expect(reader.photoIds, isEmpty);
    expect(
      t.getTopLeft(find.text('Claim summary')).dy,
      lessThan(t.getTopLeft(find.text('Pickup location')).dy),
    );
    expect(
      t.getTopLeft(find.text('Pickup location')).dy,
      lessThan(t.getTopLeft(find.text('Donations in this batch (2)')).dy),
    );
    for (final title in ['donation-a', 'donation-b']) {
      await t.ensureVisible(find.text(title));
      await t.pump();
      await t.tap(find.text(title));
      await t.pumpAndSettle();
    }
  }
  if (!reader.batch || !reader.paths || reader.photoError != null) return;
  final gallery = find.byType(DonationPhotoCarousel).first;
  await t.scrollUntilVisible(
    gallery,
    300,
    scrollable: find.byType(Scrollable).first,
  );
  // Image decoding runs on the engine's real event loop, outside the fake clock.
  await t.runAsync(() async {
    for (final image in t.widgetList<Image>(find.byType(Image))) {
      await precacheImage(image.image, t.element(gallery));
    }
  });
  await t.pumpAndSettle();
  final pageScroll = t.state<ScrollableState>(find.byType(Scrollable).first);
  pageScroll.position.jumpTo(pageScroll.position.minScrollExtent);
  await t.pumpAndSettle();
}

void main() {
  setUp(() {
    debugNetworkImageHttpClientProvider = () => PhotoHttpClient();
  });
  tearDown(() {
    debugNetworkImageHttpClientProvider = null;
  });
  testWidgets('batch cards show only their authorized donation galleries', (
    t,
  ) async {
    final reader = PhotoReader(
      batch: true,
      items: const [
        {
          'donation_id': batchDonationA,
          'item_id': 'batch-a-item',
          'item_name': 'Rice',
          'photo_image_id': 'cover-id',
          'photo_path': '$batchDonationA/cover.jpg',
        },
        {
          'donation_id': batchDonationB,
          'item_id': 'batch-b-item',
          'item_name': 'Soap',
          'photo_image_id': 'second-id',
          'photo_path': '$batchDonationB/second.jpg',
        },
      ],
    );
    await openPhotos(t, reader);
    expect(find.text('Hub Collection'), findsOneWidget);
    expect(find.text('Donations in this batch (2)'), findsOneWidget);
    expect(find.text('DN-AAAAAAAA'), findsOneWidget);
    expect(find.text('DN-BBBBBBBB'), findsOneWidget);
    expect(find.text('Donation photos and summary'), findsNothing);
    expect(find.text('Whole donations in this batch'), findsNothing);
    expect(find.text('Claim summary'), findsOneWidget);
    expect(find.text('Active'), findsOneWidget);
    expect(find.text('Confirmed'), findsOneWidget);
    for (final (title, item, itemPath, galleryPath) in [
      (
        'donation-a',
        'Rice',
        '$batchDonationA/cover.jpg',
        '$batchDonationA/second.jpg',
      ),
      (
        'donation-b',
        'Soap',
        '$batchDonationB/second.jpg',
        '$batchDonationB/cover.jpg',
      ),
    ]) {
      final tile = find.ancestor(
        of: find.text(title),
        matching: find.byType(ExpansionTile),
      );
      expect(
        find.descendant(
          of: tile,
          matching: find.text('Saved description for $title'),
        ),
        findsOneWidget,
      );
      final gallery = find.descendant(
        of: tile,
        matching: find.byType(DonationPhotoCarousel),
      );
      expect(t.widget<DonationPhotoCarousel>(gallery).paths, [galleryPath]);
      expect(
        find.descendant(of: tile, matching: find.text('Claimed')),
        findsNothing,
      );
      final itemCard = find.ancestor(
        of: find.text(item),
        matching: find.byKey(
          ValueKey(
            item == 'Rice'
                ? 'donation-item-batch-a-item'
                : 'donation-item-batch-b-item',
          ),
        ),
      );
      final image = find.descendant(of: itemCard, matching: find.byType(Image));
      expect(
        (t.widget<Image>(image).image as NetworkImage).url,
        endsWith(itemPath),
      );
    }
    expect(reader.photoIds, [batchDonationA, batchDonationB]);
    expect(
      t
          .widgetList<RawImage>(find.byType(RawImage))
          .any((image) => image.image != null),
      isTrue,
    );
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
    debugNetworkImageHttpClientProvider = null;
  });

  testWidgets(
    'direct claim resolves exact item image IDs and retries an expired URL',
    (t) async {
      final reader = PhotoReader(
        items: const [
          {
            'donation_id': 'donation-a',
            'item_id': 'first',
            'item_name': 'Cookies',
            'photo_image_id': 'cover-id',
          },
          {
            'donation_id': 'donation-a',
            'item_id': 'second',
            'item_name': 'Tea',
            'photo_image_id': 'second-id',
            'photo_path': 'donation-a/second.jpg',
          },
          {
            'donation_id': 'donation-a',
            'item_id': 'third',
            'item_name': 'Unlinked',
          },
          {
            'donation_id': 'unverified-donation',
            'item_id': 'foreign',
            'item_name': 'Unverified item',
            'photo_image_id': 'cover-id',
          },
        ],
      );
      final signed = <String>[];
      await openPhotos(
        t,
        reader,
        resolver: (path) async {
          final expired = path.endsWith('cover.jpg') && !signed.contains(path);
          signed.add(path);
          return 'https://example.invalid/${expired ? 'expired/' : ''}$path';
        },
      );
      expect(find.text('Saved description for donation-a'), findsOneWidget);
      expect(find.text('Items (4)'), findsOneWidget);
      expect(find.byType(DonationPhotoCarousel), findsNothing);
      expect(reader.photoIds, ['donation-a']);
      Finder inItem(String id, Finder child) => find.descendant(
        of: find.byKey(ValueKey('donation-item-$id')),
        matching: child,
      );
      Future<void> load(Finder image) async {
        await t.runAsync(() async {
          await precacheImage(
            t.widget<Image>(image).image,
            t.element(image),
            onError: (_, _) {},
          );
        });
        await t.pumpAndSettle();
      }

      final first = inItem('first', find.byType(Image));
      final second = inItem('second', find.byType(Image));
      await load(first);
      await load(second);
      expect(
        (t.widget<Image>(first).image as NetworkImage).url,
        endsWith('/donation-a/cover.jpg'),
      );
      expect(
        (t.widget<Image>(first).image as NetworkImage).url,
        isNot(contains('/expired/')),
      );
      expect(
        (t.widget<Image>(second).image as NetworkImage).url,
        endsWith('/donation-a/second.jpg'),
      );
      expect(signed.where((p) => p.endsWith('cover.jpg')), hasLength(2));
      for (final id in ['third', 'foreign']) {
        expect(
          inItem(id, find.byIcon(Icons.inventory_2_outlined)),
          findsOneWidget,
        );
        expect(inItem(id, find.byType(Image)), findsNothing);
      }
      await t.pumpWidget(const SizedBox());
      debugNetworkImageHttpClientProvider = null;
    },
  );

  testWidgets(
    'direct claim keeps fallbacks for legacy, unauthorized, and missing images',
    (t) async {
      final reader = PhotoReader(
        items: const [
          {
            'donation_id': 'donation-a',
            'item_id': 'legacy',
            'item_name': 'Legacy cookies',
          },
          {
            'donation_id': 'donation-a',
            'item_id': 'denied',
            'item_name': 'Unavailable photo',
            'photo_image_id': 'restricted-id',
            'photo_path': ' ',
          },
          {
            'donation_id': 'donation-a',
            'item_id': 'missing',
            'item_name': 'Missing file',
            'photo_image_id': 'missing-id',
            'photo_path': 'donation-a/missing.jpg',
          },
        ],
      );
      final signed = <String>[];
      await openPhotos(
        t,
        reader,
        resolver: (path) async {
          signed.add(path);
          return 'https://example.invalid/missing/$path';
        },
      );
      await t.pumpAndSettle();
      expect(reader.photoIds, ['donation-a']);
      expect(signed, ['donation-a/missing.jpg']);
      expect(find.byType(DonationPhotoCarousel), findsNothing);
      for (final id in ['legacy', 'denied', 'missing']) {
        final item = find.byKey(ValueKey('donation-item-$id'));
        expect(
          find.descendant(
            of: item,
            matching: find.byIcon(Icons.inventory_2_outlined),
          ),
          findsOneWidget,
        );
      }
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      debugNetworkImageHttpClientProvider = null;
    },
  );

  testWidgets('batch without authorized photos keeps its expandable details', (
    t,
  ) async {
    await openPhotos(t, PhotoReader(batch: true, paths: false));
    expect(find.byType(DonationPhotoCarousel), findsNothing);
    expect(find.text('Saved description for donation-a'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    debugNetworkImageHttpClientProvider = null;
  });
  for (final denied in [false, true]) {
    testWidgets('optional metadata error preserves claim details; denied=$denied', (
      t,
    ) async {
      await openPhotos(
        t,
        PhotoReader(
          batch: true,
          paths: false,
          photoError: denied
              ? const PostgrestException(message: 'private', code: '42501')
              : TimeoutException('private'),
        ),
      );
      expect(find.text('Claimed Pickup Details'), findsOneWidget);
      expect(
        find.text(
          denied
              ? 'Donation photos are inaccessible with your current permissions.'
              : 'Donation photos could not be loaded. Check your connection and refresh.',
        ),
        findsNWidgets(2),
      );
      expect(find.byType(DonationPhotoCarousel), findsNothing);
      expect(find.textContaining('private'), findsNothing);
      await t.pumpWidget(const SizedBox());
      debugNetworkImageHttpClientProvider = null;
    });
    testWidgets('signed URL error is distinct from empty photos; denied=$denied', (
      t,
    ) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DonationPhotoCarousel(
              paths: const ['photo.jpg'],
              showLoadErrors: true,
              urlResolver: (_) async => throw (denied
                  ? const StorageException('private', statusCode: '403')
                  : TimeoutException('private')),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(
        find.text(
          denied
              ? 'Donation photos are inaccessible with your current permissions.'
              : 'Donation photos could not be loaded. Check your connection and refresh.',
        ),
        findsOneWidget,
      );
      expect(find.text('No donation photos'), findsNothing);
      expect(find.textContaining('private'), findsNothing);
      await t.pumpWidget(const SizedBox());
      debugNetworkImageHttpClientProvider = null;
    });
  }
}
