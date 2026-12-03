// Offline UI tests for the Eligible Listings refresh states; no live Supabase
// calls. Statuses mirror get_my_ngo_eligibility_refresh_status (read only).
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/donation_pages.dart';

const listing = <String, dynamic>{
  'listing_id': 'listing-1',
  'source_type': 'DIRECT_DONATION',
  'routing_status': 'READY',
  'title': 'Food donation',
  'listing_weight_kg': 5,
};

/// A fake backend: listings and eligibility status, with optional holds so a
/// read can be kept in flight.
class Backend {
  List<Map<String, dynamic>> rows = [];
  Object? status = 'PENDING';
  int listingReads = 0;
  int statusReads = 0;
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
}

const interval = Duration(seconds: 10);

Widget page(Backend b, {bool active = true, int signal = 0}) =>
    EligibleListingsPage(
      refreshSignal: signal,
      active: active,
      listingsLoader: b.listings,
      eligibilityStatusLoader: b.eligibilityStatus,
      routingLoader: () async => true,
      pendingPollInterval: interval,
      detailsBuilder: (_) => const Scaffold(body: Text('Details')),
    );

/// Resolves pending futures without pumpAndSettle (the pending state shows an
/// endless progress indicator).
Future<void> flush(WidgetTester t) async {
  for (var i = 0; i < 5; i++) {
    await t.pump(const Duration(milliseconds: 20));
  }
}

Future<void> open(WidgetTester t, Backend b, {bool active = true}) async {
  await t.pumpWidget(MaterialApp(home: page(b, active: active)));
  await flush(t);
}

Finder get pendingView => find.byKey(const Key('eligibility-pending'));
Finder get failedView => find.byKey(const Key('eligibility-failed'));
Finder get emptyView => find.byKey(const Key('eligible-listings-empty'));
Finder get refreshButton => find.byKey(const Key('eligible-listings-refresh'));

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ngoEligibilityRefreshSignal.value = 0;
  });

  testWidgets('PENDING shows progress and Refresh, then READY loads listings', (
    t,
  ) async {
    final b = Backend();
    await open(t, b);
    expect(pendingView, findsOneWidget);
    expect(find.text(eligibleListingsPendingText), findsOneWidget);
    expect(
      find.descendant(
        of: pendingView,
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );
    expect(refreshButton, findsOneWidget);
    expect(find.text(eligibleListingsEmptyText), findsNothing);
    expect((b.listingReads, b.statusReads), (1, 1));

    // Still pending at the next check: the pending view stays on screen.
    await t.pump(interval);
    await flush(t);
    expect((b.listingReads, b.statusReads), (2, 2));
    expect(pendingView, findsOneWidget);

    // The refresh completes: the next automatic check shows the listings.
    b
      ..rows = [listing]
      ..status = 'READY';
    await t.pump(interval);
    await t.pumpAndSettle();
    expect(find.textContaining('Food donation'), findsOneWidget);
    expect(pendingView, findsNothing);
    expect(b.listingReads, 3);

    // READY is terminal: no further polling.
    await t.pump(interval * 3);
    await t.pumpAndSettle();
    expect(b.listingReads, 3);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('READY between the two reads re-reads listings once', (t) async {
    final b = Backend()..status = 'READY';
    var first = true;
    final discover = EligibleListingsPage(
      listingsLoader: () async {
        b.listingReads++;
        if (first) {
          first = false;
          return <Map<String, dynamic>>[];
        }
        return [listing];
      },
      eligibilityStatusLoader: b.eligibilityStatus,
      routingLoader: () async => true,
    );
    await t.pumpWidget(MaterialApp(home: discover));
    await t.pumpAndSettle();
    expect(find.textContaining('Food donation'), findsOneWidget);
    expect(b.listingReads, 2);
    expect(b.statusReads, 1);
  });

  testWidgets('READY with zero listings keeps the genuine empty message', (
    t,
  ) async {
    final b = Backend()..status = 'READY';
    await open(t, b);
    await t.pumpAndSettle();
    expect(emptyView, findsOneWidget);
    expect(find.text(eligibleListingsEmptyText), findsOneWidget);
    expect(refreshButton, findsOneWidget);
    expect(pendingView, findsNothing);
    // One listings read, one status read, one confirming re-read.
    expect((b.listingReads, b.statusReads), (2, 1));
    await t.pump(interval * 3);
    await t.pumpAndSettle();
    expect(b.listingReads, 2, reason: 'no polling for READY');
  });

  testWidgets('FAILED shows a failure message and a read-only Retry', (
    t,
  ) async {
    final b = Backend()..status = 'FAILED';
    await open(t, b);
    await t.pumpAndSettle();
    expect(failedView, findsOneWidget);
    expect(find.text(eligibleListingsFailedText), findsOneWidget);
    expect(find.text(eligibleListingsEmptyText), findsNothing);
    expect(
      find.descendant(of: failedView, matching: find.text('Retry')),
      findsOneWidget,
    );
    // No automatic polling for FAILED.
    await t.pump(interval * 3);
    await t.pumpAndSettle();
    expect((b.listingReads, b.statusReads), (1, 1));
    // Retry only re-reads; the page has no way to save the location again.
    await t.tap(refreshButton);
    await t.pumpAndSettle();
    expect((b.listingReads, b.statusReads), (2, 2));
    expect(failedView, findsOneWidget);
  });

  testWidgets('a status-read failure shows Unable to load listings', (t) async {
    final b = Backend()..statusThrows = true;
    await open(t, b);
    await t.pumpAndSettle();
    expect(find.text('Unable to load listings'), findsOneWidget);
    expect(find.text(eligibleListingsEmptyText), findsNothing);
    expect(pendingView, findsNothing);
    b
      ..statusThrows = false
      ..status = 'READY';
    await t.tap(find.text('Retry'));
    await t.pumpAndSettle();
    expect(emptyView, findsOneWidget);
  });

  testWidgets('an unexpected status value is an error, not an empty list', (
    t,
  ) async {
    final b = Backend()..status = 'SOMETHING_ELSE';
    await open(t, b);
    await t.pumpAndSettle();
    expect(find.text('Unable to load listings'), findsOneWidget);
    expect(find.text(eligibleListingsEmptyText), findsNothing);
  });

  testWidgets('the empty screen supports pull-to-refresh and the button', (
    t,
  ) async {
    final b = Backend()..status = 'READY';
    await open(t, b);
    await t.pumpAndSettle();
    expect(b.listingReads, 2);
    await t.fling(emptyView, const Offset(0, 400), 1000);
    await t.pumpAndSettle();
    expect(b.listingReads, 4, reason: 'pull-to-refresh re-read');
    b.rows = [listing];
    await t.tap(refreshButton);
    await t.pumpAndSettle();
    expect(find.textContaining('Food donation'), findsOneWidget);
  });

  testWidgets('manual, pull and poll refreshes never overlap', (t) async {
    final b = Backend();
    await open(t, b);
    expect(b.listingReads, 1);
    // The next read is held in flight by the automatic check.
    final hold = Completer<Object?>();
    b.holdListings = hold;
    await t.pump(interval);
    await flush(t);
    expect(b.listingReads, 2);
    // The pending view stays while that check runs; extra requests coalesce.
    expect(pendingView, findsOneWidget);
    await t.tap(refreshButton);
    await t.tap(refreshButton);
    await t.fling(pendingView, const Offset(0, 400), 1000);
    // RefreshIndicator calls onRefresh only after its snap animation; let it
    // get there so the pull is issued while the read is still in flight.
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    await flush(t);
    expect(
      find.byType(RefreshProgressIndicator),
      findsOneWidget,
      reason: 'the pull is waiting on the read in flight',
    );
    expect(b.listingReads, 2, reason: 'no overlapping reads');
    hold.complete(<Map<String, dynamic>>[]);
    await flush(t);
    // Exactly one follow-up read for the two taps and the pull together.
    expect(b.listingReads, 3);
    await t.pump(const Duration(seconds: 1));
    await flush(t);
    expect(b.listingReads, 3);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('repeated location changes reload once per in-flight read', (
    t,
  ) async {
    final b = Backend()
      ..rows = [listing]
      ..status = 'READY';
    await open(t, b);
    await t.pumpAndSettle();
    expect(find.textContaining('Food donation'), findsOneWidget);
    expect(b.listingReads, 1);

    // Saving a new location clears eligibility; the open page reloads.
    b
      ..rows = []
      ..status = 'PENDING';
    final hold = Completer<Object?>();
    b.holdListings = hold;
    ngoEligibilityRefreshSignal.value++;
    await flush(t);
    expect(b.listingReads, 2);
    // Two more quick saves while that read is in flight.
    ngoEligibilityRefreshSignal.value++;
    ngoEligibilityRefreshSignal.value++;
    await flush(t);
    expect(b.listingReads, 2);
    // The read started before the later saves answers late with rows from an
    // older location generation; they are never shown over the newer state.
    hold.complete([listing]);
    await flush(t);
    expect(b.listingReads, 3, reason: 'one coalesced follow-up read');
    expect(pendingView, findsOneWidget);
    expect(find.textContaining('Food donation'), findsNothing);

    // The latest generation completes.
    b
      ..rows = [listing]
      ..status = 'READY';
    await t.pump(interval);
    await t.pumpAndSettle();
    expect(find.textContaining('Food donation'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a hidden tab does not poll and reloads when shown again', (
    t,
  ) async {
    final b = Backend();
    await open(t, b);
    expect(b.listingReads, 1);
    await t.pumpWidget(MaterialApp(home: page(b, active: false)));
    await flush(t);
    await t.pump(interval * 3);
    await flush(t);
    expect(b.listingReads, 1, reason: 'no polling while hidden');
    await t.pumpWidget(MaterialApp(home: page(b)));
    await flush(t);
    expect(b.listingReads, 2, reason: 'reload when the tab is shown again');
    expect(pendingView, findsOneWidget);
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

  testWidgets('disposal cancels polling', (t) async {
    final b = Backend();
    await open(t, b);
    expect(b.listingReads, 1);
    await t.pumpWidget(const SizedBox());
    await t.pump(interval * 3);
    expect(b.listingReads, 1);
    // A location change after disposal is ignored.
    ngoEligibilityRefreshSignal.value++;
    await t.pump();
    expect(b.listingReads, 1);
  });

  testWidgets('listings with rows never read the status', (t) async {
    final b = Backend()
      ..rows = [listing]
      ..status = 'PENDING';
    await open(t, b);
    await t.pumpAndSettle();
    expect(find.textContaining('Food donation'), findsOneWidget);
    expect(b.statusReads, 0);
    await t.pump(interval * 3);
    await t.pumpAndSettle();
    expect(b.listingReads, 1);
  });
}
