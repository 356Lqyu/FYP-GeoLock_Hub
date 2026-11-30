import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/hub_admin/hub_admin_controller.dart';
import 'package:geolock_hub_app/hub_admin/hub_listing_page.dart';
import 'package:geolock_hub_app/hub_admin/hub_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _HubBackend {
  final write = Completer<http.Response>();
  final writes = <Map<String, dynamic>>[];
  final receiptReads = <String>[];
  bool receiptFound = false;
  bool failDetail = false;
  bool open = true;

  static http.Response json(Object body, [int status = 200]) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json'},
  );

  Future<http.Response> call(http.Request request) async {
    final params = jsonDecode(request.body) as Map<String, dynamic>;
    switch (request.url.pathSegments.last) {
      case 'get_my_hub_listings':
        return json([
          {
            'batch_id': 'batch',
            'batch_status': 'PUBLISHED',
            'category_name': 'Rice',
            'batch_donation_count': 1,
            'claim_id': 'claim',
            'case_status': open ? 'OPEN' : 'RESOLVED_RELEASED',
            'progress_stage': 'CLAIMED',
          },
        ]);
      case 'get_hub_batch_details':
        return failDetail
            ? json({'message': 'Listing read failed', 'code': 'P0001'}, 400)
            : json({'donations': []});
      case 'submit_claim_reconciliation':
        writes.add(params);
        return write.future;
      case 'get_my_coordination_receipt':
        final id = params['p_request'] as String;
        receiptReads.add(id);
        return json({
          'request_id': id,
          'found': receiptFound,
          'result': receiptFound
              ? {'claim_id': 'claim', 'outcome': 'SUCCESS'}
              : null,
        });
      default:
        fail('Unexpected request: ${request.url.path}');
    }
  }
}

void main() {
  late _HubBackend backend;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://localhost:54321',
      publishableKey: 'offline-test-key',
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false),
      httpClient: MockClient((request) async {
        final response = await backend.call(request);
        return http.Response(
          response.body,
          response.statusCode,
          headers: response.headers,
          request: request,
        );
      }),
    );
  });
  Future<HubAdminController> open(WidgetTester tester) async {
    backend = _HubBackend();
    await tester.binding.setSurfaceSize(const Size(320, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = HubAdminController(
      HubSummary.fromRow({'hub_id': 'hub', 'hub_name': 'Hub'}),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(1.3)),
          child: child!,
        ),
        home: HubListingDetailPage(
          controller: controller,
          batchId: 'batch',
          hubName: 'Hub',
        ),
      ),
    );
    await tester.pumpAndSettle();
    return controller;
  }

  Future<void> submit(WidgetTester tester) async {
    final notCollected = find.widgetWithText(OutlinedButton, 'Not collected');
    expect(
      find.text('Could not load'),
      findsNothing,
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((text) => text.data)
          .join(' | '),
    );
    await tester.scrollUntilVisible(notCollected, 150);
    await tester.pumpAndSettle();
    await tester.ensureVisible(notCollected);
    await tester.pumpAndSettle();
    await tester.tap(notCollected);
    await tester.tap(notCollected, warnIfMissed: false);
    await tester.pumpAndSettle();
    final confirm = find.widgetWithText(FilledButton, 'Not collected');
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(backend.writes, hasLength(1));
    expect(tester.widget<OutlinedButton>(notCollected).onPressed, isNull);
    expect(backend.writes.single['p_handover_confirmed'], isFalse);
  }

  testWidgets('successful save stays confirmed when listing refresh fails', (
    tester,
  ) async {
    final controller = await open(tester);
    await submit(tester);
    backend.failDetail = true;
    backend.write.complete(_HubBackend.json({'outcome': 'SUCCESS'}));
    await tester.pumpAndSettle();
    expect(
      find.text('Your answer was saved. The listing could not refresh.'),
      findsOneWidget,
    );
    expect(find.text('Could not load'), findsOneWidget);
    expect(find.textContaining('Not saved'), findsNothing);
    expect(controller.dataVersion, 1);
    expect(backend.receiptReads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a definite rejection reports failure and sends no duplicate', (
    tester,
  ) async {
    await open(tester);
    await submit(tester);
    backend.write.complete(
      _HubBackend.json({'message': 'CASE_VERSION_STALE', 'code': 'P0001'}, 400),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Not saved'), findsOneWidget);
    expect(find.text('Check answer'), findsNothing);
    expect(backend.receiptReads, [backend.writes.single['p_request']]);
    expect(backend.writes, hasLength(1));
  });

  testWidgets(
    'an uncertain save is recovered by reading the same receipt only',
    (tester) async {
      final controller = await open(tester);
      await submit(tester);
      backend.write.complete(
        _HubBackend.json({'message': 'Gateway timeout', 'code': '504'}, 504),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Not saved'), findsNothing);
      expect(find.text('Answer not yet confirmed.'), findsOneWidget);
      final otherAnswer = find.widgetWithText(FilledButton, 'Yes, collected');
      await tester.scrollUntilVisible(otherAnswer, 150);
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(otherAnswer).onPressed, isNull);
      backend.receiptFound = true;
      backend.open = false;
      await tester.tap(find.text('Check answer'));
      await tester.pumpAndSettle();
      expect(find.text('Thank you. Your answer was saved.'), findsOneWidget);
      expect(find.textContaining('Not saved'), findsNothing);
      expect(find.text('Check answer'), findsNothing);
      expect(backend.writes, hasLength(1));
      final id = backend.writes.single['p_request'];
      expect(backend.receiptReads, [id, id]);
      expect(controller.dataVersion, 1);
      expect(tester.takeException(), isNull);
    },
  );
}
