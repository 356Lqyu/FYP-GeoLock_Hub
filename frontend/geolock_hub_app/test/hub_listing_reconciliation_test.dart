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
  late final write = Completer<http.Response>();
  final writes = <Map<String, dynamic>>[];
  final receiptReads = <String>[];
  bool receiptFound = false;
  bool failDetail = false;
  bool failCase = false;
  bool canSubmit = true;
  int round = 1;
  int version = 5;
  String status = 'OPEN';
  String? blocker = 'AWAITING_COUNTERPART';
  final statements = <Map<String, dynamic>>[];

  void statement(String participant, bool answer) {
    statements.add({
      'round': round,
      'participant': participant,
      'handover_confirmed': answer,
    });
    version++;
    if (participant == 'Source') canSubmit = false;
  }

  void saved() =>
      write.complete(json({'claim_id': 'claim', 'outcome': 'SUCCESS'}));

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
            'case_id': 'case',
            // This listing intentionally stays OPEN even after evidence arrives.
            'case_status': 'OPEN',
            'progress_stage': 'CLAIMED',
          },
        ]);
      case 'get_hub_batch_details':
        return failDetail
            ? json({'message': 'Listing read failed', 'code': 'P0001'}, 400)
            : json({'donations': []});
      case 'get_my_claim_coordination':
        return failCase
            ? json({'message': 'Case unavailable', 'code': 'P0001'}, 400)
            : json({
                'contract': 'geolock.claim-coordination.v2',
                'claim_id': 'claim',
                'case_id': 'case',
                'case_status': status,
                'evidence_round': round,
                'evidence_version': version,
                'can_submit': canSubmit,
                'can_resolve': blocker == null && status == 'OPEN',
                'blocker': blocker,
                'statements': statements,
              });
      case 'submit_claim_reconciliation_v2':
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
    final supabase = await Supabase.initialize(
      url: 'http://localhost:54321',
      publishableKey: 'offline-test-key',
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false),
      httpClient: MockClient((request) async {
        if (request.url.pathSegments.last == 'token') {
          final payload = base64Url
              .encode(
                utf8.encode(
                  jsonEncode({
                    'sub': 'hub-admin',
                    'exp': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
                  }),
                ),
              )
              .replaceAll('=', '');
          return http.Response(
            jsonEncode({
              'access_token': 'eyJhbGciOiJub25lIn0.$payload.signature',
              'token_type': 'bearer',
              'expires_in': 3600,
              'refresh_token': 'offline-test-refresh',
              'user': {
                'id': 'hub-admin',
                'app_metadata': {},
                'user_metadata': {},
              },
            }),
            200,
            request: request,
            headers: {'content-type': 'application/json'},
          );
        }
        final response = await backend.call(request);
        return http.Response(
          response.body,
          response.statusCode,
          headers: response.headers,
          request: request,
        );
      }),
    );
    await supabase.client.auth.signInWithPassword(
      email: 'admin@example.invalid',
      password: 'offline-test',
    );
  });
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    backend = _HubBackend();
  });

  Future<HubAdminController> open(WidgetTester tester) async {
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
    expect(
      backend.writes,
      hasLength(1),
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((w) => w.data)
          .join(' | '),
    );
    expect(tester.widget<OutlinedButton>(notCollected).onPressed, isNull);
    expect(backend.writes.single['p_handover_confirmed'], isFalse);
    expect(backend.writes.single['p_expected_round'], backend.round);
    expect(backend.writes.single['p_expected_version'], backend.version);
  }

  Future<void> show(WidgetTester tester, String text) async {
    final value = find.text(text);
    await tester.scrollUntilVisible(value, 150);
    await tester.pumpAndSettle();
    expect(value, findsOneWidget);
  }

  testWidgets(
    'recorded Source answer replaces the buttons even when listing is OPEN',
    (tester) async {
      final controller = await open(tester);
      await submit(tester);
      backend.statement('Source', false);
      backend.saved();
      await tester.pumpAndSettle();
      await show(tester, 'Handover response submitted');
      expect(find.text('Your answer: Not collected'), findsOneWidget);
      expect(find.text("Waiting for the NGO's response."), findsOneWidget);
      expect(
        find.widgetWithText(OutlinedButton, 'Not collected'),
        findsNothing,
      );
      expect(find.widgetWithText(FilledButton, 'Yes, collected'), findsNothing);
      expect(backend.writes, hasLength(1));
      expect(controller.dataVersion, 1);
    },
  );

  testWidgets('successful save stays confirmed when listing refresh fails', (
    tester,
  ) async {
    final controller = await open(tester);
    await submit(tester);
    backend.failDetail = true;
    backend.saved();
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Your answer was saved. The handover status could not refresh.',
      ),
      findsOneWidget,
    );
    expect(find.text('Could not load'), findsOneWidget);
    expect(find.textContaining('Not saved'), findsNothing);
    expect(controller.dataVersion, 1);
    expect(backend.receiptReads, [backend.writes.single['p_request']]);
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
    expect(find.textContaining('The answer was rejected'), findsOneWidget);
    expect(find.text('Check answer'), findsNothing);
    final id = backend.writes.single['p_request'];
    expect(backend.receiptReads, [id, id]);
    expect(backend.writes, hasLength(1));
  });

  testWidgets(
    'an uncertain save is recovered by reading the same receipt only',
    (tester) async {
      await open(tester);
      await submit(tester);
      backend.write.complete(
        _HubBackend.json({'message': 'Gateway timeout', 'code': '504'}, 504),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Not saved'), findsNothing);
      await show(tester, 'Answer not yet confirmed.');
      expect(find.widgetWithText(FilledButton, 'Yes, collected'), findsNothing);
      backend.receiptFound = true;
      backend.status = 'RESOLVED_RELEASED';
      backend.canSubmit = false;
      await show(tester, 'Check answer');
      await tester.tap(find.text('Check answer'));
      await tester.pumpAndSettle();
      await show(tester, 'Resolved — released');
      expect(find.textContaining('Not saved'), findsNothing);
      expect(find.text('Check answer'), findsNothing);
      expect(backend.writes, hasLength(1));
      final id = backend.writes.single['p_request'];
      expect(backend.receiptReads, [id, id, id]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'reopening reads the existing answer, and a new round may accept a response',
    (tester) async {
      backend.statement('Source', true);
      await open(tester);
      await show(tester, 'Handover response submitted');
      expect(find.text('Your answer: Yes, collected'), findsOneWidget);
      expect(backend.writes, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      backend.round = 2;
      backend.version++;
      backend.canSubmit = true;
      backend.statement('NGO', false);
      await open(tester);
      await show(tester, 'The NGO has submitted a statement.');
      await submit(tester);
      backend.statement('Source', false);
      backend.status = 'RESOLVED_RELEASED';
      backend.saved();
      await tester.pumpAndSettle();
      await show(tester, 'Resolved — released');
      expect(
        find.widgetWithText(OutlinedButton, 'Not collected'),
        findsNothing,
      );
    },
  );

  testWidgets(
    'a uniqueness rejection rereads and displays the authoritative answer',
    (tester) async {
      await open(tester);
      await submit(tester);
      backend.statement('Source', true);
      backend.write.complete(
        _HubBackend.json({
          'message':
              'duplicate key violates unique constraint "claim_reconciliation_one_response_per_round"',
          'code': '23505',
        }, 409),
      );
      await tester.pumpAndSettle();
      await show(tester, 'Your answer: Yes, collected');
      expect(find.textContaining('rejected'), findsNothing);
      expect(backend.writes, hasLength(1));
    },
  );

  for (final (status, blocker, title) in [
    ('OPEN', null, 'Matching statements can be resolved.'),
    (
      'MANUAL_REVIEW',
      'PARTY_EVIDENCE_CONFLICT',
      'Disagreement unresolved — contact your counterpart and request joint review.',
    ),
    ('RESOLVED_COLLECTED', null, 'Resolved — collected'),
  ]) {
    testWidgets('case state shows $title without enabling another answer', (
      tester,
    ) async {
      backend.status = status;
      backend.blocker = blocker;
      backend.statement('NGO', status != 'MANUAL_REVIEW');
      backend.statement('Source', true);
      await open(tester);
      await show(tester, title);
      expect(
        find.widgetWithText(OutlinedButton, 'Not collected'),
        findsNothing,
      );
      expect(find.text("Waiting for the NGO's response."), findsNothing);
      expect(backend.writes, isEmpty);
    });
  }

  testWidgets(
    'a failed case read disables answers while leaving batch details available',
    (tester) async {
      backend.failCase = true;
      await open(tester);
      await show(
        tester,
        'Handover status is unavailable. Check the case again.',
      );
      await show(tester, 'Pickup progress');
      expect(
        find.widgetWithText(OutlinedButton, 'Not collected'),
        findsNothing,
      );
      expect(backend.writes, isEmpty);
    },
  );

  testWidgets('an open case alone does not authorize answering', (
    tester,
  ) async {
    backend.canSubmit = false;
    await open(tester);
    await show(tester, 'No response action is available for this round.');
    expect(find.text("Waiting for the NGO's response."), findsNothing);
    expect(find.widgetWithText(OutlinedButton, 'Not collected'), findsNothing);
    expect(backend.writes, isEmpty);
  });

  testWidgets(
    'a statement recorded while confirmation is open blocks the write',
    (tester) async {
      await open(tester);
      final answer = find.widgetWithText(OutlinedButton, 'Not collected');
      await tester.scrollUntilVisible(answer, 150);
      await tester.pumpAndSettle();
      await tester.tap(answer);
      await tester.pumpAndSettle();
      backend.statement('Source', true);
      await tester.tap(find.widgetWithText(FilledButton, 'Not collected'));
      await tester.pumpAndSettle();
      await show(tester, 'Your answer: Yes, collected');
      expect(backend.writes, isEmpty);
      expect(backend.receiptReads, isEmpty);
    },
  );

  testWidgets(
    'disposal retains an uncertain request and reopen checks it without writing',
    (tester) async {
      await open(tester);
      await submit(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      backend.write.complete(
        _HubBackend.json({'message': 'Gateway timeout', 'code': '504'}, 504),
      );
      await tester.pumpAndSettle();
      await open(tester);
      await show(tester, 'Answer not yet confirmed.');
      expect(
        find.widgetWithText(OutlinedButton, 'Not collected'),
        findsNothing,
      );
      expect(backend.writes, hasLength(1));
      final id = backend.writes.single['p_request'];
      expect(backend.receiptReads, [id, id]);
    },
  );
}
