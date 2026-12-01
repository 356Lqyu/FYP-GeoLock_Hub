import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolock_hub_app/dashboard_pages.dart';
import 'package:geolock_hub_app/notifications/notification_page.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

const actor = '11111111-1111-4111-8111-111111111111';
const hub = '22222222-2222-4222-8222-222222222222';
const occurredAt = '2026-12-01T01:00:00.000Z';

void main() {
  final feedCalls = <Map<String, dynamic>>[];
  var legacyFeedCalls = 0;
  late Supabase supabase;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    supabase = await Supabase.initialize(
      url: 'http://localhost:54321',
      publishableKey: 'offline-test-key',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
      ),
      httpClient: MockClient((request) async {
        final name = request.url.pathSegments.last;
        final payload = base64Url
            .encode(
              utf8.encode(
                jsonEncode({
                  'sub': actor,
                  'exp': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
                }),
              ),
            )
            .replaceAll('=', '');
        if (name == 'get_my_notification_feed') {
          feedCalls.add(jsonDecode(request.body) as Map<String, dynamic>);
        }
        if (name == 'get_my_hub_activity') legacyFeedCalls++;
        final Object body = switch (name) {
          'token' => {
            'access_token': 'eyJhbGciOiJub25lIn0.$payload.signature',
            'token_type': 'bearer',
            'expires_in': 3600,
            'refresh_token': 'offline-test-refresh',
            'user': {'id': actor, 'app_metadata': {}, 'user_metadata': {}},
          },
          'get_my_hubs' => [
            {'hub_id': hub, 'hub_name': 'Community Hub', 'capacity_kg': 100},
          ],
          'get_my_profile' => {'full_name': 'Test Account'},
          'get_my_hub_admin_status' => {'verified': true},
          'get_hub_dashboard' ||
          'get_my_hub_service_rules' ||
          'geolock_app_capabilities' => <String, Object>{},
          'get_my_routing_overview' => {
            'contract': 'geolock.ngo-routing.v1',
            'ngo_id': actor,
            'eligible_tasks': [],
            'routes': [],
          },
          'get_my_notification_feed' => [
            {
              'event_id': 'example',
              'event_type': 'DONATION_RECEIVED',
              'occurred_at': occurredAt,
              'title': 'Recorded notification',
              'message': 'A committed event.',
              'needs_action': false,
              'target_type': null,
              'target_id': null,
            },
          ],
          _ => const [],
        };
        return http.Response(
          jsonEncode(body),
          200,
          request: request,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    await supabase.client.auth.signInWithPassword(
      email: 'test@example.invalid',
      password: 'offline-test',
    );
  });
  tearDownAll(() => supabase.dispose());

  Future<void> mount(WidgetTester tester, String role) async {
    feedCalls.clear();
    legacyFeedCalls = 0;
    await tester.binding.setSurfaceSize(const Size(320, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(1.8)),
          child: child!,
        ),
        home: RoleNavigationShell(role: role, userId: actor),
      ),
    );
    await tester.pumpAndSettle();
  }

  final bell = find.byType(NotificationBell);
  Badge bellBadge(WidgetTester tester) =>
      tester.widget(find.descendant(of: bell, matching: find.byType(Badge)));

  Future<void> selectTab(WidgetTester tester, int index) async {
    await tester.tap(find.byType(NavigationDestination).at(index));
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      index,
    );
  }

  Future<void> openAndReturn(WidgetTester tester, int index) async {
    expect(bell, findsOneWidget);
    final appBar = tester.widget<AppBar>(
      find.ancestor(of: bell, matching: find.byType(AppBar)),
    );
    expect(appBar.actions?.last, isA<NotificationBell>());
    expect(find.byType(NotificationBell, skipOffstage: false), findsOneWidget);
    await tester.tap(bell);
    await tester.pumpAndSettle();
    expect(find.text('Recorded notification'), findsOneWidget);
    expect(find.byType(NotificationPage), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      index,
    );
    expect(bell, findsOneWidget);
  }

  for (final (role, count) in [('DONOR', 4), ('NGO', 5)]) {
    testWidgets('$role main tabs share one bell including Profile', (
      tester,
    ) async {
      await mount(tester, role);
      for (var index = 0; index < count; index++) {
        await selectTab(tester, index);
        if (index == count - 1) {
          expect(find.text('Your profile'), findsOneWidget);
        }
        expect(feedCalls, hasLength(index));
        expect(bellBadge(tester).isLabelVisible, isFalse);
        await openAndReturn(tester, index);
        expect(feedCalls, hasLength(index + 1));
        expect(feedCalls.last['p_role'], role);
        expect(feedCalls.last['p_hub'], isNull);
      }
      await tester.pump(const Duration(minutes: 1));
      expect(feedCalls, hasLength(count));
      expect(legacyFeedCalls, 0);
    });
  }

  testWidgets('Hub keeps one badge and one poller while switching tabs', (
    tester,
  ) async {
    await mount(tester, 'HUB_ADMIN');
    expect(feedCalls.map((call) => call['p_limit']), [61]);
    expect(bellBadge(tester).isLabelVisible, isTrue);
    await selectTab(tester, 1);
    expect(bellBadge(tester).isLabelVisible, isTrue);
    await selectTab(tester, 2);
    expect(bellBadge(tester).isLabelVisible, isTrue);
    await selectTab(tester, 4);
    expect(find.text('Your profile'), findsOneWidget);
    expect(bellBadge(tester).isLabelVisible, isTrue);
    expect(feedCalls, hasLength(1));
    await openAndReturn(tester, 4);
    expect(bellBadge(tester).isLabelVisible, isFalse);
    for (var index = 0; index < 4; index++) {
      await selectTab(tester, index);
      await openAndReturn(tester, index);
      expect(bellBadge(tester).isLabelVisible, isFalse);
    }
    final preferences = await SharedPreferences.getInstance();
    expect(
      preferences.getString('geolock.hub.notifications_seen.$hub.$actor'),
      occurredAt,
    );
    expect(feedCalls.map((call) => call['p_limit']), [61, 51, 51, 51, 51, 51]);
    expect(
      feedCalls.every(
        (call) => call['p_role'] == 'HUB_ADMIN' && call['p_hub'] == hub,
      ),
      isTrue,
    );
    await tester.pump(const Duration(minutes: 1));
    await tester.pumpAndSettle();
    expect(feedCalls.map((call) => call['p_limit']), [
      61,
      51,
      51,
      51,
      51,
      51,
      61,
    ]);
    expect(bellBadge(tester).isLabelVisible, isFalse);
    expect(
      legacyFeedCalls,
      1,
    ); // The Hub dashboard's existing activity preview.
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
