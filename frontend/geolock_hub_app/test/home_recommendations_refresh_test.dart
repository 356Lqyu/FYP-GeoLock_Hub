// Offline UI tests for NGO Home -> Recommended listings during an eligibility
// refresh; no live Supabase calls. Statuses mirror the read-only
// get_my_ngo_eligibility_refresh_status RPC.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/dashboard_pages.dart';
import 'package:geolock_hub_app/donation_pages.dart';

Map<String, dynamic> listing(String title) => {
  'listing_id': 'listing-$title',
  'source_type': 'DIRECT_DONATION',
  'collection_path': 'DIRECT_HOUSEHOLD',
  'routing_status': 'READY',
  'title': title,
  'listing_weight_kg': 5,
  'distance_m': 1200,
  'listing_created_at': '2026-12-03T09:00:00Z',
  'primary_image_path': null,
};

/// A fake backend for Home: listings and eligibility status, with an optional
/// hold so a listings read can be kept in flight.
class Backend {
  List<Map<String, dynamic>> rows = [];
  Object? status = 'PENDING';
  int listingReads = 0;
  int statusReads = 0;
  int claimReads = 0;
  Completer<Object?>? holdListings;
  bool statusThrows = false;

  Future<Object?> listings() async {
    listingReads++;
    final hold = holdListings;
    if (hold != null) {
      holdListings = null;
      return hold.future;
    }
    return List<Map<String, dynamic>>.from(rows);
  }

  Future<Object?> eligibilityStatus() async {
    statusReads++;
    if (statusThrows) throw StateError('status read failed');
    return status;
  }

  Future<Object?> claims() async {
    claimReads++;
    return <Map<String, dynamic>>[];
  }
}

const interval = Duration(seconds: 10);

Widget home(Backend b, {bool active = true}) => NgoHomePage(
  active: active,
  listingsLoader: b.listings,
  eligibilityStatusLoader: b.eligibilityStatus,
  claimsLoader: b.claims,
  routingLoader: () async => true,
  ngoNameLoader: () async => 'Test NGO',
  pendingPollInterval: interval,
);

/// Resolves pending futures without pumpAndSettle (the pending card shows an
/// endless progress indicator).
Future<void> flush(WidgetTester t) async {
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 20));
  }
}

Future<void> open(WidgetTester t, Backend b, {bool active = true}) async {
  t.view.physicalSize = const Size(800, 2400);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(body: home(b, active: active)),
    ),
  );
  await flush(t);
}

Finder get pendingCard => find.byKey(const Key('home-eligibility-pending'));
Finder get refreshButton => find.byKey(const Key('home-eligibility-refresh'));
Finder get failedCard => find.byKey(const Key('home-eligibility-failed'));
Finder get preview => find.byType(ListingPreviewCard);
const emptyTitle = 'No eligible listings returned';

/// The value shown in the Discovery results statistic.
Finder discoveryValue(String value) => find.descendant(
  of: find.byKey(const Key('home-discovery-results')),
  matching: find.text(value),
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ngoEligibilityRefreshSignal.value = 0;
  });

  testWidgets('PENDING shows Updating, then READY loads the first three', (
    t,
  ) async {
    final b = Backend();
    await open(t, b);
    expect(pendingCard, findsOneWidget);
    expect(find.text(eligibleListingsPendingText), findsOneWidget);
    expect(
      find.descendant(
        of: pendingCard,
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );
    expect(refreshButton, findsOneWidget);
    expect(discoveryValue('Updating'), findsOneWidget);
    expect(discoveryValue('0'), findsNothing);
    expect(find.text(emptyTitle), findsNothing);
    expect((b.listingReads, b.statusReads), (1, 1));

    // Still pending at the next automatic check: the card stays.
    await t.pump(interval);
    await flush(t);
    expect((b.listingReads, b.statusReads), (2, 2));
    expect(pendingCard, findsOneWidget);
    expect(discoveryValue('Updating'), findsOneWidget);

    // The refresh completes: the next check loads the recommendations.
    b
      ..rows = [for (var i = 1; i <= 5; i++) listing('Donation $i')]
      ..status = 'READY';
    await t.pump(interval);
    await t.pumpAndSettle();
    expect(pendingCard, findsNothing);
    expect(preview, findsNWidgets(3), reason: 'first three listings only');
    expect(find.text('Donation 1'), findsOneWidget);
    expect(discoveryValue('5'), findsOneWidget);
    expect(b.listingReads, 3);

    // READY is terminal: no more polling, and claims are not re-read by polls.
    final claims = b.claimReads;
    await t.pump(interval * 3);
    await t.pumpAndSettle();
    expect(b.listingReads, 3);
    expect(b.claimReads, claims);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('READY with zero results keeps the genuine empty state', (
    t,
  ) async {
    final b = Backend()..status = 'READY';
    await open(t, b);
    await t.pumpAndSettle();
    expect(find.text(emptyTitle), findsOneWidget);
    expect(discoveryValue('0'), findsOneWidget);
    expect(pendingCard, findsNothing);
    // One read, one status read, one confirming re-read; no polling.
    expect((b.listingReads, b.statusReads), (2, 1));
    await t.pump(interval * 3);
    await t.pumpAndSettle();
    expect(b.listingReads, 2);
  });

  testWidgets('FAILED shows a failure message and a read-only Retry', (
    t,
  ) async {
    final b = Backend()..status = 'FAILED';
    await open(t, b);
    await t.pumpAndSettle();
    expect(failedCard, findsOneWidget);
    expect(find.text(eligibleListingsFailedText), findsOneWidget);
    expect(find.text(emptyTitle), findsNothing);
    await t.pump(interval * 3);
    await t.pumpAndSettle();
    expect((b.listingReads, b.statusReads), (1, 1), reason: 'no polling');
    // Retry only re-reads; Home cannot save the location again.
    await t.tap(find.descendant(of: failedCard, matching: find.text('Retry')));
    await t.pumpAndSettle();
    expect((b.listingReads, b.statusReads), (2, 2));
    expect(failedCard, findsOneWidget);
  });

  testWidgets('LOCATION_REQUIRED shows guidance to set the location', (
    t,
  ) async {
    final b = Backend()..status = 'LOCATION_REQUIRED';
    await open(t, b);
    await t.pumpAndSettle();
    expect(
      find.byKey(const Key('home-eligibility-location-required')),
      findsOneWidget,
    );
    expect(
      find.textContaining('operating location in Profile'),
      findsOneWidget,
    );
    expect(find.text(emptyTitle), findsNothing);
  });

  for (final (name, setUpBackend) in <(String, void Function(Backend))>[
    ('a status-read failure', (b) => b.statusThrows = true),
    ('an unexpected status', (b) => b.status = 'SOMETHING_ELSE'),
  ]) {
    testWidgets('$name shows an error with Retry, not an empty state', (
      t,
    ) async {
      final b = Backend();
      setUpBackend(b);
      await open(t, b);
      await t.pumpAndSettle();
      expect(find.text('Unable to load recommendations.'), findsOneWidget);
      expect(find.text(emptyTitle), findsNothing);
      expect(pendingCard, findsNothing);
      b
        ..statusThrows = false
        ..status = 'READY'
        ..rows = [listing('Donation 1')];
      await t.tap(find.text('Retry').first);
      await t.pumpAndSettle();
      expect(preview, findsOneWidget);
    });
  }

  testWidgets('a location save reloads Home and shows the new pending state', (
    t,
  ) async {
    final b = Backend()
      ..rows = [listing('Donation 1')]
      ..status = 'READY';
    await open(t, b);
    await t.pumpAndSettle();
    expect(preview, findsOneWidget);
    expect(b.listingReads, 1);

    // Saving clears eligibility; Home reloads straight away.
    b
      ..rows = []
      ..status = 'PENDING';
    ngoEligibilityRefreshSignal.value++;
    await flush(t);
    expect(b.listingReads, 2);
    expect(preview, findsNothing);
    expect(pendingCard, findsOneWidget);
    expect(discoveryValue('Updating'), findsOneWidget);

    b
      ..rows = [listing('Donation 2')]
      ..status = 'READY';
    await t.pump(interval);
    await t.pumpAndSettle();
    expect(find.text('Donation 2'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a late older response never shows stale recommendations', (
    t,
  ) async {
    final b = Backend()
      ..rows = [listing('Old donation')]
      ..status = 'READY';
    await open(t, b);
    await t.pumpAndSettle();
    expect(find.text('Old donation'), findsOneWidget);

    // A read for the old location is in flight when the location changes
    // (twice); it answers late with old rows.
    b
      ..rows = []
      ..status = 'PENDING';
    final hold = Completer<Object?>();
    b.holdListings = hold;
    ngoEligibilityRefreshSignal.value++;
    await flush(t);
    expect(b.listingReads, 2);
    expect(find.text('Old donation'), findsNothing, reason: 'invalidated');
    ngoEligibilityRefreshSignal.value++;
    ngoEligibilityRefreshSignal.value++;
    await flush(t);
    expect(b.listingReads, 2, reason: 'no overlapping reads');
    hold.complete([listing('Old donation')]);
    await flush(t);
    expect(b.listingReads, 3, reason: 'one coalesced follow-up read');
    expect(find.text('Old donation'), findsNothing);
    expect(pendingCard, findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('manual Refresh during a poll read is coalesced', (t) async {
    final b = Backend();
    await open(t, b);
    expect(b.listingReads, 1);
    final hold = Completer<Object?>();
    b.holdListings = hold;
    await t.pump(interval);
    await flush(t);
    expect(b.listingReads, 2);
    // The pending card stays while the automatic check runs.
    expect(pendingCard, findsOneWidget);
    await t.tap(refreshButton);
    await t.tap(refreshButton);
    await flush(t);
    expect(b.listingReads, 2, reason: 'no overlapping reads');
    hold.complete(<Map<String, dynamic>>[]);
    await flush(t);
    expect(b.listingReads, 3, reason: 'one follow-up for both taps');
    await t.pump(const Duration(seconds: 1));
    await flush(t);
    expect(b.listingReads, 3);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('no automatic check runs while a read is in flight', (t) async {
    final b = Backend();
    await open(t, b);
    // A location save starts a held read; the pending poll must not add a
    // second read while it runs.
    final hold = Completer<Object?>();
    b.holdListings = hold;
    ngoEligibilityRefreshSignal.value++;
    await flush(t);
    expect(b.listingReads, 2);
    await t.pump(interval * 2);
    await flush(t);
    expect(b.listingReads, 2, reason: 'no poll while a read runs');
    hold.complete(<Map<String, dynamic>>[]);
    await flush(t);
    expect(b.listingReads, 2, reason: 'no extra read when it finishes');
    await t.pump(interval);
    await flush(t);
    expect(b.listingReads, 3, reason: 'polling resumes after the read');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('hidden Home does not poll and reloads when shown again', (
    t,
  ) async {
    final b = Backend();
    await open(t, b);
    expect(b.listingReads, 1);
    await t.pumpWidget(
      MaterialApp(home: Scaffold(body: home(b, active: false))),
    );
    await flush(t);
    await t.pump(interval * 3);
    await flush(t);
    expect(b.listingReads, 1, reason: 'no polling while hidden');
    await t.pumpWidget(MaterialApp(home: Scaffold(body: home(b))));
    await flush(t);
    expect(b.listingReads, 2, reason: 'reload when Home is shown again');
    expect(pendingCard, findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a covering route stops polling', (t) async {
    final b = Backend();
    await open(t, b);
    expect(b.listingReads, 1);
    final navigator = t.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Other page')),
        ),
      ),
    );
    await flush(t);
    await t.pump(const Duration(seconds: 1));
    await t.pump(interval * 3);
    await flush(t);
    expect(b.listingReads, 1, reason: 'no polling under another route');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('disposal cancels polling and location reloads', (t) async {
    final b = Backend();
    await open(t, b);
    expect(b.listingReads, 1);
    await t.pumpWidget(const SizedBox());
    await t.pump(interval * 3);
    expect(b.listingReads, 1);
    ngoEligibilityRefreshSignal.value++;
    await t.pump();
    expect(b.listingReads, 1);
  });

  testWidgets('recommendations with rows never read the status', (t) async {
    final b = Backend()
      ..rows = [listing('Donation 1'), listing('Donation 2')]
      ..status = 'PENDING';
    await open(t, b);
    await t.pumpAndSettle();
    expect(preview, findsNWidgets(2));
    expect(discoveryValue('2'), findsOneWidget);
    expect(b.statusReads, 0);
    await t.pump(interval * 3);
    await t.pumpAndSettle();
    expect(b.listingReads, 1);
  });
}
