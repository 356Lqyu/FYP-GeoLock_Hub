import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:geolock_hub_app/claim_request.dart';
import 'package:geolock_hub_app/donation_pages.dart';

const listing = <String, dynamic>{
  'listing_id': 'listing-1',
  'source_type': 'DIRECT_DONATION',
  'routing_status': 'READY',
  'title': 'Food donation',
  'listing_weight_kg': 5,
};
const conflict = <String, dynamic>{
  'outcome': 'CONFLICT',
  'reason_code': 'CLAIM_CONFLICT',
};
const success = <String, dynamic>{'outcome': 'SUCCESS', 'claim_id': 'claim-1'};
const key = 'geolock_claim_request_ngo-a_listing-1';

class Harness {
  bool available = true;
  bool failRead = false;
  int reads = 0;
  final requests = <String>[];
  Future<Object?> Function()? send;
  final refresh = Completer<Object?>();
  bool holdRefresh = false;
  List<Map<String, dynamic>> constituents = const [];
  int successes = 0;
  Map<String, dynamic> listingData = listing;

  Widget page({String actor = 'ngo-a', String? savedRequestId}) =>
      NgoListingDetailsPage(
        listing: listingData,
        identity: () => actor,
        routingLoader: () async => true,
        listingsLoader: () async {
          reads++;
          if (holdRefresh && reads > 1) return refresh.future;
          if (failRead) throw StateError('private diagnostic');
          return available ? [listingData] : [];
        },
        detailsLoader: () async => {
          'images': <Map<String, dynamic>>[],
          'constituents': constituents,
          'listing_discovered_available': true,
          'progress_status': 'AVAILABLE',
        },
        claimSender: (_, request) async {
          requests.add(request);
          return send == null ? conflict : await send!();
        },
        onSuccess: () => successes++,
        savedRequestId: savedRequestId,
      );
}

Finder get claim => find.widgetWithText(FilledButton, 'Claim listing');
bool enabled(WidgetTester tester) =>
    tester.widget<FilledButton>(claim).onPressed != null;
Future<void> mount(
  WidgetTester tester,
  Harness h, {
  String actor = 'ngo-a',
}) async {
  await tester.pumpWidget(MaterialApp(home: h.page(actor: actor)));
  await tester.pumpAndSettle();
  expect(find.text('Refresh availability'), findsNothing);
  expect(find.text('Back to Donations'), findsNothing);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('saved retry works without discovery and reuses only its UUID', (
    t,
  ) async {
    const request = 'saved-request';
    SharedPreferences.setMockInitialValues({key: request});
    final pending = Completer<Object?>();
    final h = Harness()
      ..available = false
      ..send = (() => pending.future);
    await t.pumpWidget(MaterialApp(home: h.page(savedRequestId: request)));
    final retry = find.widgetWithText(FilledButton, 'Retry saved claim');
    final handler = t.widget<FilledButton>(retry).onPressed!;
    handler();
    handler();
    await t.pump();
    expect(h.requests, [request]);
    expect(h.reads, 0);
    expect(claim, findsNothing);
    pending.complete({...success, 'replayed': true});
    await t.pumpAndSettle();
    expect(h.successes, 1);
    expect((await SharedPreferences.getInstance()).getString(key), isNull);
  });

  testWidgets('saved retry with missing key makes no RPC call', (t) async {
    final h = Harness()..available = false;
    await t.pumpWidget(
      MaterialApp(home: h.page(savedRequestId: 'old-request')),
    );
    await t.tap(find.widgetWithText(FilledButton, 'Retry saved claim'));
    await t.pumpAndSettle();
    expect(h.requests, isEmpty);
    expect((await SharedPreferences.getInstance()).getString(key), isNull);
  });

  group('no permitted pickup within the claim lease', () {
    const windowRefusal = <String, dynamic>{
      'outcome': 'INELIGIBLE',
      'reason_code': 'PICKUP_WINDOW_UNAVAILABLE',
      'claim_id': null,
      'replayed': false,
    };

    testWidgets('household listing: explains pickup hours and stays claimable', (
      t,
    ) async {
      final pending = Completer<Object?>();
      final h = Harness()..send = (() => pending.future);
      await mount(t, h);
      final handler = t.widget<FilledButton>(claim).onPressed!;
      handler();
      handler();
      await t.pump();
      // Rapid repeated taps send one request.
      expect(h.requests, hasLength(1));
      expect(find.text('Confirming claim…'), findsOneWidget);
      pending.complete(windowRefusal);
      await t.pumpAndSettle();

      expect(
        find.byKey(const Key('pickup-window-unavailable')),
        findsOneWidget,
      );
      expect(find.text('Pickup not available yet'), findsOneWidget);
      expect(
        find.text(
          'This household pickup cannot finish within the permitted hours '
          'before the claim would expire. Try claiming closer to pickup hours.',
        ),
        findsOneWidget,
      );
      await t.tap(find.text('OK'));
      await t.pumpAndSettle();

      // Not a conflict: the listing stays open and the button stays usable.
      expect(h.successes, 0);
      expect(find.textContaining('availability changed'), findsNothing);
      expect(find.textContaining('Claim confirmed'), findsNothing);
      expect(claim, findsOneWidget);
      expect(enabled(t), isTrue);
      // The refusal is terminal, so the saved retry ID is cleared and the next
      // tap is a new request that the database checks again.
      expect((await SharedPreferences.getInstance()).getString(key), isNull);
      h.send = () async => success;
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(h.requests, hasLength(2));
      expect(h.requests[1], isNot(h.requests[0]));
      expect(h.successes, 1);
    });

    testWidgets('hub batch listing: explains the hub operating hours', (
      t,
    ) async {
      final h = Harness()
        ..listingData = {...listing, 'source_type': 'HUB_BATCH'}
        ..send = (() async => windowRefusal);
      await mount(t, h);
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(find.text('Pickup not available yet'), findsOneWidget);
      expect(
        find.text(
          'This community hub is not available for pickup within the current '
          'claim period. Please try claiming closer to its operating hours.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('This household pickup'), findsNothing);
      await t.tap(find.text('OK'));
      await t.pumpAndSettle();
      expect(enabled(t), isTrue);
    });

    testWidgets('a claim conflict is still reported as a conflict', (t) async {
      final h = Harness();
      await mount(t, h);
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(find.text('Pickup not available yet'), findsNothing);
    });

    testWidgets(
      'an unconfirmed outcome is not shown as a pickup-time refusal',
      (t) async {
        final h = Harness()
          ..send = (() async => {'outcome': 'INELIGIBLE', 'reason_code': null});
        await mount(t, h);
        await t.tap(claim);
        await t.pumpAndSettle();
        expect(find.text('Pickup not available yet'), findsNothing);
        expect(find.textContaining('outcome is unconfirmed'), findsOneWidget);
      },
    );
  });

  testWidgets('routing rejection displays its typed reason', (t) async {
    final h = Harness()
      ..send = (() async => {
        'outcome': 'INELIGIBLE',
        'reason_code': 'ROUTE_UNAVAILABLE',
      });
    await mount(t, h);
    await t.tap(claim);
    await t.pumpAndSettle();
    expect(
      find.text('No directed road route is available for this listing.'),
      findsOneWidget,
    );
  });

  testWidgets(
    'successful claim keeps confirmation and clears terminal request',
    (t) async {
      final h = Harness()..send = (() async => success);
      await mount(t, h);
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(h.successes, 1);
      expect(find.textContaining('Claim confirmed.'), findsOneWidget);
      expect((await SharedPreferences.getInstance()).getString(key), isNull);
    },
  );

  testWidgets('competing NGO conflict does not invent ownership explanation', (
    t,
  ) async {
    var owned = false;
    final a = Harness()
      ..send = (() async {
        owned = true;
        return success;
      });
    await mount(t, a);
    await t.tap(claim);
    await t.pumpAndSettle();
    await t.pumpWidget(const SizedBox());
    final b = Harness();
    b.send = () async {
      expect(owned, isTrue);
      b.available = false;
      return conflict;
    };
    await mount(t, b, actor: 'ngo-b');
    await t.tap(claim);
    await t.pumpAndSettle();
    expect(b.successes, 0);
    expect(enabled(t), isFalse);
    // Hedged wording only: no claimant identity and no raw backend code.
    expect(find.text('Claim conflict'), findsOneWidget);
    expect(find.text(claimConflictMessage), findsOneWidget);
    expect(find.textContaining('may have already claimed'), findsOneWidget);
    expect(find.textContaining('claimed by another NGO'), findsNothing);
    expect(find.textContaining('ngo-a'), findsNothing);
    expect(find.textContaining('CLAIM_CONFLICT'), findsNothing);
  });

  testWidgets(
    'definite rejection disables stale page while refresh is pending',
    (t) async {
      t.view.physicalSize = const Size(1000, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final h = Harness()
        ..holdRefresh = true
        ..constituents = [
          {
            'donation_id': 'donation-a',
            'title': 'Food donation',
            'donation_description': 'Saved eligible description',
          },
        ];
      await mount(t, h);
      expect(find.text('Saved eligible description'), findsOneWidget);
      await t.tap(claim);
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      expect(enabled(t), isFalse);
      expect(find.textContaining('Eligible in the latest'), findsNothing);
      expect(find.text('Current status · Available'), findsNothing);
      expect(find.text('Saved eligible description'), findsNothing);
      h.refresh.complete([]);
      await t.pumpAndSettle();
      expect(find.textContaining('Unavailable to claim'), findsOneWidget);
      expect(find.text('Description'), findsNothing);
      expect(h.requests.length, 1);
    },
  );

  testWidgets(
    'eligible batch descriptions belong to their donation at 320 px',
    (tester) async {
      tester.view.physicalSize = const Size(320, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final batch = {...listing, 'source_type': 'HUB_BATCH', 'title': 'Batch'};
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(1.2)),
            child: child!,
          ),
          home: NgoListingDetailsPage(
            listing: batch,
            identity: () => 'ngo-a',
            routingLoader: () async => true,
            listingsLoader: () async => [batch],
            detailsLoader: () async => {
              'images': <Map<String, dynamic>>[],
              'listing_discovered_available': true,
              'progress_status': 'PUBLISHED',
              'constituents': <Map<String, dynamic>>[
                for (final (title, description) in [
                  ('Rice', 'Four unopened bags of rice.'),
                  ('Beans', 'Three unopened bags of beans.'),
                  ('Other', ' \t'),
                ])
                  {
                    'donation_id': title,
                    'title': title,
                    'donation_description': description,
                    'total_weight_kg': 5,
                  },
              ],
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final (title, description) in [
        ('Rice', 'Four unopened bags of rice.'),
        ('Beans', 'Three unopened bags of beans.'),
        ('Other', null),
      ]) {
        final titleFinder = find.text(title);
        await tester.scrollUntilVisible(titleFinder, 200);
        final tile = find.ancestor(
          of: titleFinder,
          matching: find.byType(ExpansionTile),
        );
        await tester.tap(titleFinder);
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: tile,
            matching: find.text(description ?? 'Description'),
          ),
          description == null ? findsNothing : findsOneWidget,
        );
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('trusted refresh confirms unavailable and clears terminal UUID', (
    t,
  ) async {
    final h = Harness();
    h.send = () async {
      h.available = false;
      return conflict;
    };
    await mount(t, h);
    await t.tap(claim);
    await t.pumpAndSettle();
    expect(enabled(t), isFalse);
    expect(h.reads, 2);
    expect(find.text('Unavailable to claim'), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getString(key), isNull);
  });

  testWidgets(
    'reopening rechecks availability before a fresh deliberate attempt',
    (t) async {
      final h = Harness();
      h.send = () async {
        h.available = false;
        return conflict;
      };
      await mount(t, h);
      await t.tap(claim);
      await t.pumpAndSettle();
      final first = h.requests.single;
      h.available = true;
      h.send = () async => success;
      await t.pumpWidget(const SizedBox());
      await mount(t, h);
      expect(enabled(t), isTrue);
      expect(find.text('Donation availability changed'), findsNothing);
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(h.requests.length, 2);
      expect(h.requests.last, isNot(first));
    },
  );

  testWidgets('refresh failure removes eligible display and stays disabled', (
    t,
  ) async {
    final h = Harness();
    h.send = () async {
      h.failRead = true;
      return conflict;
    };
    await mount(t, h);
    await t.tap(claim);
    await t.pumpAndSettle();
    expect(enabled(t), isFalse);
    expect(find.text('Unable to verify availability'), findsWidgets);
    expect(find.textContaining('Eligible in the latest'), findsNothing);
    expect(find.textContaining('private diagnostic'), findsNothing);
  });

  testWidgets('uncertain network error reuses UUID only on manual retry', (
    t,
  ) async {
    final h = Harness()
      ..send = (() async => throw TimeoutException('network secret'));
    await mount(t, h);
    await t.tap(claim);
    await t.pumpAndSettle();
    expect(h.requests.length, 1);
    expect(h.reads, 1);
    expect(
      find.textContaining('Claim outcome is unconfirmed.'),
      findsOneWidget,
    );
    expect(find.textContaining('network secret'), findsNothing);
    final saved = (await SharedPreferences.getInstance()).getString(key);
    expect(saved, h.requests.single);
    h.send = () async => success;
    await t.tap(claim);
    await t.pumpAndSettle();
    expect(h.requests, [saved, saved]);
  });

  testWidgets('rapid taps send one pending request', (t) async {
    final pending = Completer<Object?>();
    final h = Harness()..send = (() => pending.future);
    await mount(t, h);
    await t.tap(claim);
    await t.tap(claim);
    await t.pump();
    expect(h.requests.length, 1);
    pending.complete(success);
    await t.pumpAndSettle();
    expect(h.successes, 1);
  });

  testWidgets('rollback receipt remains distinct and preserves retry UUID', (
    t,
  ) async {
    final h = Harness()
      ..send = (() async => {
        'outcome': 'ERROR',
        'reason_code': 'CLAIM_TRANSACTION_ROLLED_BACK',
        'rollback_confirmed': true,
        'failure_audit_id': 'receipt',
      });
    await mount(t, h);
    await t.tap(claim);
    await t.pumpAndSettle();
    expect(find.textContaining('database rolled back'), findsOneWidget);
    expect(find.text('Donation availability changed'), findsNothing);
    expect(
      (await SharedPreferences.getInstance()).getString(key),
      h.requests.single,
    );
    expect(h.reads, 1);
  });

  testWidgets('initial authorized absence never enables claim', (t) async {
    final h = Harness()..available = false;
    await mount(t, h);
    expect(enabled(t), isFalse);
    expect(h.requests, isEmpty);
  });

  testWidgets('back action returns to discovery and allows list refresh', (
    t,
  ) async {
    var returns = 0;
    final h = Harness();
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                await Navigator.of(
                  context,
                ).push(MaterialPageRoute<void>(builder: (_) => h.page()));
                returns++;
              },
              child: const Text('Donations'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('Donations'));
    await t.pumpAndSettle();
    expect(find.text('Refresh availability'), findsNothing);
    expect(find.text('Back to Donations'), findsNothing);
    expect(find.byType(BackButton), findsOneWidget);
    expect(enabled(t), isTrue);
    await t.pageBack();
    await t.pumpAndSettle();
    expect(returns, 1);
    expect(find.text('Donations'), findsOneWidget);
  });

  testWidgets(
    'stale detail automatically returns and pending discovery cannot reopen it',
    (t) async {
      final h = Harness()..available = false;
      final pending = Completer<Object?>();
      var reads = 0;
      await t.pumpWidget(
        MaterialApp(
          home: EligibleListingsPage(
            listingsLoader: () async {
              reads++;
              if (reads == 1) return [listing];
              return await pending.future;
            },
            routingLoader: () async => true,
            detailsBuilder: (_) => h.page(),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.textContaining('Food donation'));
      await t.pump();
      // Advance both route transitions while the parent refresh remains pending.
      for (var frame = 0; frame < 12; frame++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(NgoListingDetailsPage), findsNothing);
      expect(find.textContaining('Food donation'), findsNothing);
      expect(h.requests, isEmpty);
      pending.complete([]);
      await t.pumpAndSettle();
      expect(find.textContaining('No eligible listings'), findsOneWidget);
    },
  );

  for (final response in ['timeout', 'unknown', 'malformed']) {
    testWidgets('$response on pushed details preserves navigation and UUID', (
      t,
    ) async {
      final h = Harness()
        ..send = (() async {
          if (response == 'timeout') throw TimeoutException('lost');
          if (response == 'unknown') return {'outcome': 'UNKNOWN'};
          return null;
        });
      await t.pumpWidget(
        MaterialApp(
          home: EligibleListingsPage(
            listingsLoader: () async => [listing],
            routingLoader: () async => true,
            detailsBuilder: (_) => h.page(),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.textContaining('Food donation'));
      await t.pumpAndSettle();
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(find.byType(NgoListingDetailsPage), findsOneWidget);
      expect(
        find.textContaining('Claim outcome is unconfirmed.'),
        findsOneWidget,
      );
      expect(
        (await SharedPreferences.getInstance()).getString(key),
        h.requests.single,
      );
    });
  }

  testWidgets('disposed details do not navigate or show a late message', (
    t,
  ) async {
    final h = Harness();
    final pending = Completer<Object?>();
    h.send = () => pending.future;
    await t.pumpWidget(
      MaterialApp(
        home: EligibleListingsPage(
          listingsLoader: () async => [listing],
          routingLoader: () async => true,
          detailsBuilder: (_) => h.page(),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.textContaining('Food donation'));
    await t.pumpAndSettle();
    await t.tap(claim);
    await t.pump();
    await t.pageBack();
    await t.pumpAndSettle();
    pending.complete(conflict);
    await t.pumpAndSettle();
    expect(find.byType(EligibleListingsPage), findsOneWidget);
    expect(find.textContaining('Donation availability changed'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('initial read failure keeps claim disabled', (t) async {
    final h = Harness()..failRead = true;
    await mount(t, h);
    expect(enabled(t), isFalse);
    expect(find.text('Unable to verify availability'), findsWidgets);
  });

  testWidgets('actual discovery page refreshes after rejected details return', (
    t,
  ) async {
    final h = Harness();
    var discoveryReads = 0;
    await t.pumpWidget(
      MaterialApp(
        home: EligibleListingsPage(
          listingsLoader: () async {
            discoveryReads++;
            return h.available ? [listing] : [];
          },
          routingLoader: () async => true,
          detailsBuilder: (_) => h.page(),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.textContaining('Food donation'));
    await t.pumpAndSettle();
    h.send = () async {
      h.available = false;
      return conflict;
    };
    await t.tap(claim);
    await t.pumpAndSettle();
    expect(find.byType(NgoListingDetailsPage), findsNothing);
    // First attempt: details close and Discover shows the titled notice.
    expect(find.text('Claim conflict'), findsOneWidget);
    expect(find.text(claimConflictMessage), findsOneWidget);
    expect(
      find.text('This listing is no longer available to claim.'),
      findsNothing,
    );
    expect(discoveryReads, 2);
    expect(find.textContaining('Food donation'), findsNothing);
    expect(find.textContaining('No eligible listings'), findsOneWidget);
  });

  group('Claim conflict notice', () {
    Finder title() => find.text('Claim conflict');

    testWidgets(
      'CONFLICT / CLAIM_CONFLICT shows a bold title and the message',
      (t) async {
        // A real CLAIM_CONFLICT means the locked listing is no longer
        // AVAILABLE, so the trusted refresh that follows no longer lists it.
        final h = Harness();
        h.send = () async {
          h.available = false;
          return conflict;
        };
        await mount(t, h);
        await t.tap(claim);
        await t.pumpAndSettle();
        expect(title(), findsOneWidget);
        expect(find.text(claimConflictMessage), findsOneWidget);
        expect(t.widget<Text>(title()).style?.fontWeight, FontWeight.bold);
        // Title above the explanation, inside the SnackBar.
        expect(
          find.descendant(of: find.byType(SnackBar), matching: title()),
          findsOneWidget,
        );
        expect(
          t.getTopLeft(title()).dy,
          lessThan(t.getTopLeft(find.text(claimConflictMessage)).dy),
        );
        expect(find.textContaining('CLAIM_CONFLICT'), findsNothing);
        expect(h.successes, 0);
        expect(enabled(t), isFalse);
      },
    );

    testWidgets('a replayed CLAIM_CONFLICT shows the same notice', (t) async {
      final h = Harness()..send = (() async => {...conflict, 'replayed': true});
      await mount(t, h);
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(title(), findsOneWidget);
      expect(find.text(claimConflictMessage), findsOneWidget);
      expect(h.requests.length, 1);
    });

    testWidgets(
      'a saved retry that returns CLAIM_CONFLICT finishes the attempt',
      (t) async {
        const request = 'saved-request';
        SharedPreferences.setMockInitialValues({key: request});
        final h = Harness()
          ..available = false
          ..send = (() async => {...conflict, 'replayed': true});
        await t.pumpWidget(MaterialApp(home: h.page(savedRequestId: request)));
        final retry = find.widgetWithText(FilledButton, 'Retry saved claim');
        await t.tap(retry);
        await t.pumpAndSettle();
        expect(h.requests, [request]);
        expect(h.reads, 0, reason: 'saved retry does not rediscover');
        // Shown on the page and in the SnackBar.
        expect(title(), findsNWidgets(2));
        expect(find.text(claimConflictMessage), findsNWidgets(2));
        expect(t.widget<FilledButton>(retry).onPressed, isNull);
        expect(h.successes, 0);
      },
    );

    for (final (outcome, reason, expected) in <(String, String, String)>[
      ('CONFLICT', 'LISTING_EXPIRED', 'This listing has expired.'),
      ('CONFLICT', 'LISTING_NOT_FOUND', 'This listing is no longer available.'),
      (
        'CONFLICT',
        'DONATION_NOT_READY',
        'This donation is no longer ready for pickup.',
      ),
      (
        'INELIGIBLE',
        'ROUTE_UNAVAILABLE',
        'No directed road route is available for this listing.',
      ),
      (
        'CONFLICT',
        'SOMETHING_NEW',
        'The database declined this claim. Refresh before trying again.',
      ),
      // The title needs both the CONFLICT outcome and the CLAIM_CONFLICT code.
      (
        'INELIGIBLE',
        'CLAIM_CONFLICT',
        'This listing is no longer available to claim.',
      ),
    ]) {
      testWidgets('$outcome / $reason keeps its own message, no title', (
        t,
      ) async {
        final h = Harness()
          ..send = (() async => {'outcome': outcome, 'reason_code': reason});
        await mount(t, h);
        await t.tap(claim);
        await t.pumpAndSettle();
        expect(title(), findsNothing);
        expect(find.text(claimConflictMessage), findsNothing);
        expect(find.text(expected), findsOneWidget);
      });
    }

    testWidgets('PICKUP_WINDOW_UNAVAILABLE keeps its dialog, no title', (
      t,
    ) async {
      final h = Harness()
        ..send = (() async => {
          'outcome': 'INELIGIBLE',
          'reason_code': 'PICKUP_WINDOW_UNAVAILABLE',
        });
      await mount(t, h);
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(find.text('Pickup not available yet'), findsOneWidget);
      expect(title(), findsNothing);
    });

    testWidgets('CONFLICT without a reason stays unconfirmed, no title', (
      t,
    ) async {
      final h = Harness()..send = (() async => {'outcome': 'CONFLICT'});
      await mount(t, h);
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(title(), findsNothing);
      expect(
        find.textContaining('Claim outcome is unconfirmed.'),
        findsOneWidget,
      );
      expect(
        (await SharedPreferences.getInstance()).getString(key),
        h.requests.single,
      );
    });

    testWidgets('an uncertain network error keeps its message and UUID', (
      t,
    ) async {
      final h = Harness()
        ..send = (() async => throw TimeoutException('network secret'));
      await mount(t, h);
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(title(), findsNothing);
      expect(
        find.textContaining('Claim outcome is unconfirmed.'),
        findsOneWidget,
      );
      expect(
        (await SharedPreferences.getInstance()).getString(key),
        h.requests.single,
      );
    });

    testWidgets('a rollback receipt keeps its message and UUID', (t) async {
      final h = Harness()
        ..send = (() async => {
          'outcome': 'ERROR',
          'reason_code': 'CLAIM_TRANSACTION_ROLLED_BACK',
          'rollback_confirmed': true,
          'failure_audit_id': 'receipt',
        });
      await mount(t, h);
      await t.tap(claim);
      await t.pumpAndSettle();
      expect(title(), findsNothing);
      expect(find.textContaining('database rolled back'), findsOneWidget);
      expect(
        (await SharedPreferences.getInstance()).getString(key),
        h.requests.single,
      );
    });

    for (final (width, scale) in [(320.0, 1.0), (320.0, 1.3), (360.0, 1.3)]) {
      testWidgets(
        'the notice is fully readable at ${width.toInt()} px, ${scale}x text',
        (t) async {
          t.view.physicalSize = Size(width, 1600);
          t.view.devicePixelRatio = 1;
          addTearDown(t.view.resetPhysicalSize);
          addTearDown(t.view.resetDevicePixelRatio);
          final h = Harness()..send = (() async => conflict);
          await t.pumpWidget(
            MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: TextScaler.linear(scale)),
                child: child!,
              ),
              home: h.page(),
            ),
          );
          await t.pumpAndSettle();
          await t.ensureVisible(claim);
          await t.tap(claim);
          await t.pumpAndSettle();
          for (final text in [title(), find.text(claimConflictMessage)]) {
            expect(text, findsOneWidget);
            expect(
              t.renderObject<RenderParagraph>(text).didExceedMaxLines,
              isFalse,
            );
            final rect = t.getRect(text);
            expect(rect.left, greaterThanOrEqualTo(0));
            expect(rect.right, lessThanOrEqualTo(width));
          }
          expect(t.takeException(), isNull);
        },
      );
    }
  });
}
