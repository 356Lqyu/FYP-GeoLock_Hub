// Synthetic test transports only. No Supabase connection or live evidence.
import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:geolock_hub_app/routing/ngo_routing_repository.dart';
import 'package:geolock_hub_app/ui/pickup_type_badge.dart';
import 'package:geolock_hub_app/routing/ngo_fleet_page.dart';
import 'package:geolock_hub_app/routing/ngo_routes_page.dart';
import 'package:geolock_hub_app/routing/pickup_identity.dart';

const verifiedVehicleProfile = {
  'user_id': 'synthetic-ngo',
  'role': 'NGO',
  'location_status': 'VERIFIED',
};

Map<String, dynamic> vehicle() => {
  'vehicle_id': 'synthetic-v',
  'ngo_user_id': 'synthetic-ngo',
  'vehicle_version': 4,
  'vehicle_label': 'Synthetic van',
  'payload_capacity_kg': 100,
  'active_flag': true,
  'available_for_planning': true,
  'eligible_for_planning': true,
};
Map<String, dynamic> fleet() => {
  'vehicles': [vehicle()],
  'fleet_outcome': 'AVAILABLE_VEHICLES',
};
Map<String, dynamic> detail({bool authorized = true, bool start = true}) => {
  'contract': 'geolock.ngo-routing.v1',
  'ngo_id': 'synthetic-ngo',
  'route_id': 'synthetic-route',
  'route_status': 'AUTHORISED',
  'authorization_confirmed': authorized,
  'vehicle_id': 'synthetic-v',
  'depot_road_node_id': '101',
  'total_distance_km': 2,
  'total_duration_min': 8,
  'can_close': false,
  'can_cancel': false,
  'stops': [
    {
      'task_id': 'synthetic-task',
      'claim_id': 'synthetic-claim',
      'title': 'Synthetic pickup',
      'stop_order': 1,
      'task_status': 'PLANNED',
      'load_kg': 10,
      'pickup_road_node_id': '102',
      'can_start': start,
      'can_complete': false,
    },
  ],
};
Map<String, dynamic> fields() => {
  'p_label': 'Synthetic van',
  'p_vehicle_type': 'VAN',
  'p_capacity_kg': 100,
  'p_fixed_cost_rm': 10,
  'p_distance_cost_rm_per_km': 1,
  'p_max_route_duration_min': 120,
  'p_available': false,
};

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('hub identity stays visible without a route photo', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(400, 1500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const listingId = 'a172c340-1623-469e-8b62-11487c2db902';
    const path = 'test/authorized-photo.webp';
    final photoRequests = <String>[];
    final detailRequests = <String>[];
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      pickupPhotoUrl: (path) async {
        photoRequests.add(path);
        throw StateError('Simulated Storage rejection');
      },
      rpc: (name, params) async => switch (name) {
        'list_my_vehicles' => fleet(),
        'get_my_routing_overview' => {
          'ngo_id': 'synthetic-ngo',
          'contract': 'geolock.ngo-routing.v1',
          'authorization_enforced': true,
          'policy_id': 'policy',
          'routes': [],
          'eligible_tasks': [
            {
              'task_id': 'synthetic-task',
              'claim_id': 'synthetic-claim',
              'title': null,
              'source_type': 'HUB_BATCH',
              'task_status': 'CONFIRMED',
              'load_kg': 7.5,
            },
          ],
        },
        'get_my_claim_cards_v2' => [
          {
            'claim_id': 'synthetic-claim',
            'listing_id': listingId,
            'lease_id': 'lease',
            'claim_status': 'ACTIVE',
            'lease_status': 'ACTIVE',
            'task_status': 'CONFIRMED',
            'source_type': 'HUB_BATCH',
            'title': 'Community Hub Batch',
            'primary_image_path': path,
            'lease_expires_at': '2026-11-30T11:06:00Z',
            'server_now': '2026-11-30T05:30:00Z',
            'lease_is_expired': false,
            'lease_recovery_pending': false,
          },
        ],
        'get_claimed_listing_detail' => () {
          detailRequests.add(params['p_claim'] as String);
          return {
            'claim_id': 'synthetic-claim',
            'listing_id': listingId,
            'source_type': 'HUB_BATCH',
            'donation_ids': ['a172c341-1623-469e-8b62-11487c2db902'],
          };
        }(),
        'get_my_authorized_route' => {
          ...detail(start: false),
          'route_status': 'IN_PROGRESS',
          'stops': [
            {
              ...routingRows(detail()['stops']).single,
              'title': null,
              'source_type': 'HUB_BATCH',
              'task_status': 'DISPATCHED',
              'can_start': false,
              'can_complete': false,
            },
          ],
        },
        _ => fail('Unexpected RPC: $name'),
      },
    );
    await tester.pumpWidget(MaterialApp(home: NgoRoutesPage(repository: repo)));
    await tester.pumpAndSettle();
    expect(find.text('Community Hub Batch'), findsOneWidget);
    expect(find.text('LS-A172C340'), findsOneWidget);
    expect(find.text('7.5 kg'), findsOneWidget);
    expect(
      find.widgetWithText(PickupTypeBadge, 'Hub Collection'),
      findsOneWidget,
    );
    expect(find.byType(PickupThumbnail), findsOneWidget);
    expect(photoRequests, [path]);
    expect(detailRequests, ['synthetic-claim']);
    expect(find.text('DN-A172C341'), findsNothing);

    await tester.pumpWidget(
      MaterialApp(
        home: NgoRouteDetailPage(
          routeId: 'synthetic-route',
          repository: repo,
          mapBuilder: (_) => const SizedBox(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('1. Community Hub Batch'), findsOneWidget);
    expect(find.text('LS-A172C340'), findsOneWidget);
    expect(find.byType(PickupThumbnail), findsNothing);
    expect(photoRequests, [path]);
    final complete = find.widgetWithText(FilledButton, 'Complete pickup');
    expect(tester.widget<FilledButton>(complete).onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('planning progress and uncertain result stay by Generate Route', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final loadingFleet = Completer<Object?>();
    final pending = Completer<Object?>();
    final writes = <Map<String, dynamic>>[];
    final plans = <Map<String, dynamic>>[];
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      rpc: (name, params) async => switch (name) {
        'list_my_vehicles' => loadingFleet.future,
        'get_my_claim_cards_v2' => [],
        'get_my_routing_overview' => {
          'ngo_id': 'synthetic-ngo',
          'contract': 'geolock.ngo-routing.v1',
          'authorization_enforced': true,
          'policy_id': 'policy',
          'routes': [],
          'eligible_tasks': [
            for (var i = 0; i < 12; i++)
              {
                'claim_id': 'claim-$i',
                'title': 'Pickup $i',
                'task_status': 'CONFIRMED',
                'load_kg': 10,
                'server_now': '2026-10-22T01:00:00Z',
                'lease_expires_at': '2026-10-22T01:30:00Z',
              },
          ],
        },
        'begin_my_routing_snapshot' => () {
          writes.add(params);
          return {'ngo_id': 'synthetic-ngo', 'snapshot_id': 'snapshot'};
        }(),
        _ => throw StateError('Unexpected RPC: $name'),
      },
      planner: (body) {
        plans.add(body);
        return pending.future;
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(1.2)),
          child: child!,
        ),
        home: NgoRoutesPage(repository: repo),
      ),
    );
    await tester.pump();
    final generate = find.byKey(const Key('generate-route'));
    expect(find.byKey(const Key('route-setup-loading')), findsOneWidget);
    expect(tester.widget<FilledButton>(generate).onPressed, isNull);
    loadingFleet.complete(fleet());
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Lease remaining at last refresh: 30 min'),
      findsWidgets,
    );
    expect(find.textContaining('Eligible for routing'), findsNothing);
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    final scrollable = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(generate, 280, scrollable: scrollable);
    await tester.tap(generate);
    await tester.pump();
    expect(find.text('Generating route…'), findsOneWidget);
    expect(find.text('Proposed route'), findsNothing);
    expect(tester.widget<FilledButton>(generate).onPressed, isNull);
    await tester.pump();
    expect(plans, hasLength(1));
    pending.completeError(TimeoutException('synthetic timeout'));
    await tester.pumpAndSettle();
    expect(find.text('Proposed route'), findsNothing);

    final feedback = find.byKey(const Key('routing-error'));
    expect(feedback.hitTestable(), findsOneWidget);
    expect(find.textContaining('outcome is not confirmed'), findsOneWidget);
    expect(find.byKey(const Key('route-status-support')), findsOneWidget);
    expect(writes.single['p_vehicle_ids'], ['synthetic-v']);
    expect(plans.single, {
      'request_id': writes.single['p_request'],
      'snapshot_id': 'snapshot',
    });
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'completion rechecks authority and sends the exact handover contract',
    () async {
      final calls = <String>[];
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          calls.add(name);
          if (name == 'get_my_authorized_route') {
            return {
              ...detail(start: false),
              'stops': [
                {
                  ...(detail()['stops'] as List).single as Map<String, dynamic>,
                  'task_status': 'DISPATCHED',
                  'can_start': false,
                  'can_complete': true,
                },
              ],
            };
          }
          expect(name, 'complete_pickup');
          expect(params, {
            'p_claim': 'synthetic-claim',
            'p_handover_confirmed': true,
          });
          return null;
        },
      );
      await repo.pickup('synthetic-route', 'synthetic-task', complete: true);
      expect(calls, ['get_my_authorized_route', 'complete_pickup']);
    },
  );

  test(
    'route close and cancellation respect separate fresh backend flags',
    () async {
      for (final close in [false, true]) {
        var allowed = false;
        final calls = <String>[];
        final repo = NgoRoutingRepository(
          identity: () => 'synthetic-ngo',
          rpc: (name, params) async {
            calls.add(name);
            if (name == 'get_my_authorized_route') {
              return {
                ...detail(),
                'can_close': close && allowed,
                'can_cancel': !close && allowed,
              };
            }
            expect(
              name,
              close ? 'close_my_collected_route' : 'cancel_my_unstarted_route',
            );
            expect(params, {
              'p_route': 'synthetic-route',
              if (close) 'p_depot_return_confirmed': true,
            });
            return null;
          },
        );
        await expectLater(
          close
              ? repo.close('synthetic-route')
              : repo.cancel('synthetic-route'),
          throwsStateError,
        );
        expect(calls, ['get_my_authorized_route']);
        allowed = true;
        await (close
            ? repo.close('synthetic-route')
            : repo.cancel('synthetic-route'));
        expect(
          calls.last,
          close ? 'close_my_collected_route' : 'cancel_my_unstarted_route',
        );
      }
    },
  );

  test(
    'uncertain mixed closure retries only the original request after a protected receipt read',
    () async {
      var closeCalls = 0;
      final requestIds = <String>[];
      final calls = <String>[];
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          calls.add(name);
          if (name == 'get_my_authorized_route') {
            return {
              ...detail(),
              'can_close': true,
              'closure_outcome': 'ABANDONED',
            };
          }
          if (name == 'get_my_mixed_route_close_receipt') {
            return {'found': false, 'request_id': params['p_request']};
          }
          expect(name, 'close_my_resolved_route');
          requestIds.add(params['p_request'] as String);
          if (closeCalls++ == 0) {
            throw TimeoutException('response lost after send');
          }
          return {
            'route_id': 'synthetic-route',
            'route_status': 'ABANDONED',
            'request_id': params['p_request'],
          };
        },
      );
      await expectLater(
        repo.close('synthetic-route'),
        throwsA(isA<TimeoutException>()),
      );
      await repo.close('synthetic-route');
      expect(requestIds, hasLength(2));
      expect(requestIds[0], isNotEmpty);
      expect(requestIds[1], requestIds[0]);
      expect(
        calls.where((name) => name == 'get_my_mixed_route_close_receipt'),
        hasLength(1),
      );
    },
  );

  test(
    'committed mixed closure timeout is confirmed from its protected receipt',
    () async {
      var committed = false;
      final requestIds = <String>[];
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          if (name == 'get_my_authorized_route') {
            return {
              ...detail(),
              'can_close': true,
              'closure_outcome': 'ABANDONED',
            };
          }
          if (name == 'get_my_mixed_route_close_receipt') {
            final request = params['p_request'];
            return {
              'found': committed,
              'request_id': request,
              if (committed) 'route_id': 'synthetic-route',
              if (committed)
                'result': {
                  'route_id': 'synthetic-route',
                  'route_status': 'ABANDONED',
                  'request_id': request,
                },
            };
          }
          expect(name, 'close_my_resolved_route');
          requestIds.add(params['p_request'] as String);
          committed = true;
          throw TimeoutException('synthetic committed response loss');
        },
      );
      await expectLater(
        repo.close('synthetic-route'),
        throwsA(isA<TimeoutException>()),
      );
      await repo.close('synthetic-route');
      expect(requestIds, hasLength(1));
    },
  );

  testWidgets(
    'a missing policy disables planning even with vehicles and a worker',
    (tester) async {
      var planningCalls = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async => name == 'list_my_vehicles'
            ? fleet()
            : {
                'contract': 'geolock.ngo-routing.v1',
                'ngo_id': 'synthetic-ngo',
                'authorization_enforced': true,
                'policy_id': null,
                'eligible_tasks': [
                  {'task_id': 'synthetic-task'},
                ],
                'routes': [],
              },
        planner: (_) async {
          planningCalls++;
          return {};
        },
      );
      await tester.pumpWidget(
        MaterialApp(home: NgoRoutesPage(repository: repo)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('routing-policy-unavailable')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('generate-route')))
            .onPressed,
        isNull,
      );
      expect(planningCalls, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'route detail explains blocked departure without enabling pickup',
    (tester) async {
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (_, params) async => {
          ...detail(start: false),
          'dispatch_block_reason': 'BEFORE_AUTHORIZED_DEPARTURE',
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: NgoRouteDetailPage(
            routeId: 'synthetic-route',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('authorized departure time'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('start-route')))
            .onPressed,
        isNull,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'five C1 RPCs use current version, owned identity and stable registration retry',
    () async {
      final calls = <String>[];
      final payloads = <Map<String, dynamic>>[];
      var fail = true;
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          calls.add(name);
          payloads.add(Map.of(params));
          if (name == 'list_my_vehicles') return fleet();
          if (name == 'register_my_vehicle' && fail) {
            fail = false;
            throw Exception('synthetic lost response');
          }
          return vehicle();
        },
      );
      await expectLater(repo.register(fields()), throwsException);
      await repo.register(fields());
      expect(payloads[0]['p_request_id'], payloads[1]['p_request_id']);
      expect(await repo.pendingRegistration(), isEmpty);
      await repo.fleet();
      await repo.updateVehicle(
        vehicle(),
        Map.of(fields())..remove('p_available'),
      );
      await repo.availability(vehicle(), false);
      await repo.deactivate(vehicle());
      expect(calls.toSet(), {
        'register_my_vehicle',
        'list_my_vehicles',
        'update_my_vehicle',
        'set_my_vehicle_availability',
        'deactivate_my_vehicle',
      });
      for (final p in payloads) {
        expect(p.containsKey('p_ngo'), isFalse);
        expect(p.containsKey('ngo_user_id'), isFalse);
      }
      expect(payloads.last['p_expected_version'], 4);
    },
  );

  test('cross-owner vehicle is rejected before RPC', () async {
    var calls = 0;
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      rpc: (n, p) async {
        calls++;
        return {};
      },
    );
    await expectLater(
      repo.deactivate({...vehicle(), 'ngo_user_id': 'other'}),
      throwsFormatException,
    );
    expect(calls, 0);
  });

  test('late account-switched fleet response is discarded', () async {
    String? owner = 'synthetic-ngo';
    final pending = Completer<Object?>();
    final repo = NgoRoutingRepository(
      identity: () => owner,
      rpc: (n, p) => pending.future,
    );
    final read = repo.fleet();
    owner = 'other';
    pending.complete(fleet());
    await expectLater(read, throwsStateError);
  });

  test('unauthenticated calls never reach RPC', () async {
    var calls = 0;
    final repo = NgoRoutingRepository(
      identity: () => null,
      rpc: (n, p) async {
        calls++;
        return {};
      },
    );
    await expectLater(repo.fleet(), throwsStateError);
    expect(calls, 0);
  });

  test(
    'pickup requires a fresh backend check and never trusts task status alone',
    () async {
      final calls = <String>[];
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (n, p) async {
          calls.add(n);
          return detail(authorized: false);
        },
      );
      await expectLater(
        repo.pickup('synthetic-route', 'synthetic-task', complete: false),
        throwsStateError,
      );
      expect(calls, ['get_my_authorized_route']);
    },
  );

  test(
    'confirmed pickup uses the protected RPC without client NGO IDs',
    () async {
      final calls = <String>[];
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (n, p) async {
          calls.add(n);
          if (n == 'get_my_authorized_route') return detail();
          expect(p, {'p_claim': 'synthetic-claim'});
          return null;
        },
      );
      await repo.pickup('synthetic-route', 'synthetic-task', complete: false);
      expect(calls, ['get_my_authorized_route', 'start_pickup']);
    },
  );

  test('wrong route identity is rejected', () async {
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      rpc: (n, p) async => {...detail(), 'route_id': 'other'},
    );
    await expectLater(repo.detail('synthetic-route'), throwsFormatException);
  });

  test('authorization retries preserve exact request and departure', () async {
    final requests = <Map<String, dynamic>>[];
    var fail = true;
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      rpc: (n, p) async {
        requests.add(p);
        if (fail) {
          fail = false;
          throw Exception('synthetic timeout');
        }
        return {
          'candidate_id': 'candidate',
          'route_ids': ['synthetic-route'],
        };
      },
    );
    final depart = DateTime.utc(2026, 10, 24, 12);
    await expectLater(repo.authorize('candidate', depart), throwsException);
    await repo.authorize('candidate', depart);
    expect(requests[0], requests[1]);
  });

  test(
    'planning captures selected vehicles in PostgreSQL before invoking worker',
    () async {
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (n, p) async {
          expect(n, 'begin_my_routing_snapshot');
          expect(p['p_vehicle_ids'], ['synthetic-v']);
          return {'ngo_id': 'synthetic-ngo', 'snapshot_id': 'snapshot'};
        },
        planner: (body) async {
          expect(body, {'request_id': 'request', 'snapshot_id': 'snapshot'});
          return {
            'ngo_id': 'synthetic-ngo',
            'snapshot_id': 'snapshot',
            'kind': 'ADVISORY_CANDIDATE',
            'dispatch_authority_issued': true,
          };
        },
      );
      await expectLater(
        repo.plan(['synthetic-v'], 'request', 'policy'),
        throwsFormatException,
      );
    },
  );

  testWidgets('empty fleet explicitly reports no feasible route', (
    tester,
  ) async {
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      rpc: (n, p) async => {
        'vehicles': [],
        'fleet_outcome': 'NO_FEASIBLE_PLAN',
      },
    );
    await tester.pumpWidget(MaterialApp(home: NgoFleetPage(repository: repo)));
    await tester.pumpAndSettle();
    expect(find.textContaining('cannot invent a vehicle'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'narrow fleet cards allow edits and both toggle directions without deactivation',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 840));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var available = true;
      var labelText = 'Synthetic van';
      final availabilityChanges = <bool>[];
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          switch (name) {
            case 'list_my_vehicles':
              return {
                'vehicles': [
                  {
                    ...vehicle(),
                    'vehicle_label': labelText,
                    'vehicle_type': 'Refrigerated box van',
                    'available_for_planning': available,
                    'eligible_for_planning': available,
                    'fixed_cost_rm': 15,
                    'distance_cost_rm_per_km': 2.5,
                    'max_route_duration_min': 180,
                  },
                  {
                    ...vehicle(),
                    'vehicle_id': 'retired-v',
                    'vehicle_label': 'Retired van',
                    'active_flag': false,
                    'available_for_planning': false,
                    'eligible_for_planning': false,
                  },
                ],
              };
            case 'get_my_profile':
              return verifiedVehicleProfile;
            case 'set_my_vehicle_availability':
              final requested = !available;
              expect(params, {
                'p_vehicle_id': 'synthetic-v',
                'p_expected_version': 4,
                'p_available': requested,
              });
              availabilityChanges.add(requested);
              available = requested;
              return {};
            case 'update_my_vehicle':
              expect(params['p_vehicle_id'], 'synthetic-v');
              expect(params['p_expected_version'], 4);
              expect(params['p_vehicle_type'], 'Refrigerated box van');
              expect(params['p_max_route_duration_min'], 30);
              labelText = params['p_label'] as String;
              return {...vehicle(), 'vehicle_label': labelText};
            default:
              fail('Unexpected RPC: $name');
          }
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(1.2)),
            child: child!,
          ),
          home: NgoFleetPage(repository: repo),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Available'), findsOneWidget);
      expect(find.text('180 min'), findsOneWidget);
      expect(find.text('RM 2.5/km'), findsOneWidget);
      expect(find.text('Register vehicle'), findsOneWidget);
      expect(find.text('Deactivate'), findsNothing);
      final semantics = tester.ensureSemantics();
      try {
        await tester.pump();
        expect(find.bySemanticsLabel('Deactivate'), findsNothing);
      } finally {
        semantics.dispose();
      }
      expect(find.text('Reactivate'), findsNothing);
      await tester.scrollUntilVisible(find.text('Retired van'), 200);
      expect(find.text('Deactivated'), findsOneWidget);
      expect(find.byType(SwitchListTile), findsOneWidget);
      expect(find.text('Edit'), findsOneWidget);
      await tester.pump(const Duration(seconds: 31));
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
        isNull,
      );
      await tester.scrollUntilVisible(find.text('Refresh fleet'), -200);
      await tester.tap(find.text('Refresh fleet'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      final label = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, 'Vehicle Name / Label'),
      );
      expect(label.controller!.text, 'Synthetic van');
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Vehicle Name / Label'),
        'Updated van',
      );
      expect(find.text('Refrigerated box van'), findsOneWidget);
      final duration = find.widgetWithText(
        TextFormField,
        'Maximum Route Duration (minutes)',
      );
      final save = find.byKey(const Key('save-vehicle'));
      await tester.scrollUntilVisible(
        duration,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(duration, '29');
      await tester.pump();
      expect(
        find.text('Minimum route duration is 30 minutes.'),
        findsOneWidget,
      );
      await tester.scrollUntilVisible(
        save,
        160,
        scrollable: find.byType(Scrollable).first,
      );
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      await tester.ensureVisible(duration);
      await tester.enterText(duration, '30');
      await tester.pump();
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.text('Updated van'), findsOneWidget);
      await tester.tap(find.text('Available for planning'));
      await tester.pumpAndSettle();
      expect(find.text('Unavailable'), findsOneWidget);
      await tester.tap(find.text('Available for planning'));
      await tester.pumpAndSettle();
      expect(find.text('Available'), findsOneWidget);
      expect(availabilityChanges, [false, true]);
      expect(find.text('Deactivate'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('planning excludes vehicles with their availability toggle off', (
    tester,
  ) async {
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      rpc: (name, _) async => switch (name) {
        'list_my_vehicles' => {
          'vehicles': [
            {
              ...vehicle(),
              'available_for_planning': false,
              'eligible_for_planning': false,
            },
          ],
        },
        'get_my_claim_cards_v2' => [],
        'get_my_routing_overview' => {
          'contract': 'geolock.ngo-routing.v1',
          'ngo_id': 'synthetic-ngo',
          'policy_id': 'policy',
          'authorization_enforced': true,
          'eligible_tasks': [
            {'claim_id': 'claim-1', 'title': 'Pickup', 'load_kg': 10},
          ],
          'routes': [],
        },
        _ => fail('Unexpected RPC: $name'),
      },
      planner: (_) async => fail('No planning expected'),
    );
    await tester.pumpWidget(MaterialApp(home: NgoRoutesPage(repository: repo)));
    await tester.pumpAndSettle();
    final selection = tester.widget<CheckboxListTile>(
      find.byType(CheckboxListTile),
    );
    expect(selection.value, isFalse);
    expect(selection.onChanged, isNull);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('generate-route')))
          .onPressed,
      isNull,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'account switch clears the previous NGO fleet even if refresh fails',
    (tester) async {
      String? owner = 'synthetic-ngo';
      final events = StreamController<void>.broadcast();
      final repo = NgoRoutingRepository(
        identity: () => owner,
        identityChanges: events.stream,
        rpc: (n, p) async {
          if (owner == 'synthetic-ngo') {
            return fleet();
          }
          throw StateError('Synthetic new account read failure');
        },
      );
      await tester.pumpWidget(
        MaterialApp(home: NgoFleetPage(repository: repo)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Synthetic van'), findsOneWidget);
      owner = 'other-ngo';
      events.add(null);
      await tester.pumpAndSettle();
      expect(find.text('Synthetic van'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await events.close();
    },
  );

  testWidgets('vehicle form validates fields, depot and single submission', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final submission = Completer<Object?>();
    final writes = <Map<String, dynamic>>[];
    var depotVerified = false;
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      rpc: (name, params) async => switch (name) {
        'list_my_vehicles' => {
          'vehicles': [],
          'fleet_outcome': 'NO_FEASIBLE_PLAN',
        },
        'get_my_profile' => {
          ...verifiedVehicleProfile,
          'location_status': depotVerified ? 'VERIFIED' : 'SETUP_REQUIRED',
        },
        'register_my_vehicle' => () {
          writes.add(params);
          return submission.future;
        }(),
        _ => fail('Unexpected RPC: $name'),
      },
    );
    await tester.pumpWidget(MaterialApp(home: NgoFleetPage(repository: repo)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Register vehicle'));
    await tester.pumpAndSettle();
    final save = find.byKey(const Key('save-vehicle'));
    bool canSave() => tester.widget<FilledButton>(save).onPressed != null;
    Finder field(String label) => find.widgetWithText(TextFormField, label);
    Future<void> enter(String label, String value) async {
      await tester.enterText(field(label), value);
      await tester.pump();
    }

    const name = 'Vehicle Name / Label';
    const capacity = 'Capacity (kg)';
    const fixed = 'Fixed Cost (RM)';
    const distance = 'Distance Cost per km (RM)';
    const duration = 'Maximum Route Duration (minutes)';
    expect(tester.widget<TextFormField>(field(capacity)).controller!.text, '');
    expect(canSave(), isFalse);
    await enter(name, 'Donation truck');
    await enter(name, '');
    expect(find.text('Vehicle name is required.'), findsOneWidget);
    await enter(name, 'Donation truck');
    await enter(capacity, '-1');
    expect(find.text('Enter a positive number.'), findsOneWidget);
    expect(canSave(), isFalse);
    await enter(capacity, '110.125');
    await enter(fixed, '12.345');
    expect(find.text('Use at most 2 decimal places.'), findsOneWidget);
    await enter(fixed, '0');
    await enter(distance, '0.12525');
    expect(find.text('Use at most 4 decimal places.'), findsOneWidget);
    await enter(distance, '0.1252');
    await enter(duration, '30');
    expect(canSave(), isFalse, reason: 'type and depot are required');
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Truck').last);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextFormField>(field(capacity)).controller!.text,
      '110.125',
    );
    expect(canSave(), isFalse, reason: 'depot must be verified');
    depotVerified = true;
    await tester.tap(find.text('Check depot again'));
    await tester.pumpAndSettle();
    expect(canSave(), isTrue, reason: '30 minutes is valid');
    for (final (input, message) in [
      ('29', 'Minimum route duration is 30 minutes.'),
      ('0', 'Minimum route duration is 30 minutes.'),
      ('-1', 'Minimum route duration is 30 minutes.'),
      ('241', 'Maximum route duration is 240 minutes.'),
      ('30.5', 'Enter a whole number of minutes.'),
      ('abc', 'Enter a whole number of minutes.'),
      ('', 'Maximum route duration is required.'),
    ]) {
      await enter(duration, input);
      expect(find.text(message), findsOneWidget);
      expect(
        tester.widget<TextFormField>(field(duration)).controller!.text,
        input,
      );
      expect(canSave(), isFalse);
    }
    expect(writes, isEmpty);
    await enter(duration, '240');
    expect(canSave(), isTrue);
    await tester.tap(save);
    await tester.pump();
    expect(find.text('Saving…'), findsOneWidget);
    expect(canSave(), isFalse);
    await tester.tap(save, warnIfMissed: false);
    await tester.pump();
    expect(writes, hasLength(1));
    expect(writes.single, containsPair('p_vehicle_type', 'TRUCK'));
    expect(writes.single, containsPair('p_capacity_kg', 110.125));
    expect(writes.single, containsPair('p_fixed_cost_rm', 0));
    expect(writes.single, containsPair('p_distance_cost_rm_per_km', 0.1252));
    expect(writes.single, containsPair('p_max_route_duration_min', 240));
    submission.complete(vehicle());
    await tester.pumpAndSettle();
    expect(find.text('NGO vehicles'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'saved vehicle registration replays the original legacy payload',
    (tester) async {
      final saved = {
        'p_request_id': 'old-request',
        ...fields(),
        'p_vehicle_type': 'Custom refrigerated van',
        'p_max_route_duration_min': 10.5,
      };
      SharedPreferences.setMockInitialValues({
        'ngo_vehicle_registration_synthetic-ngo': jsonEncode(saved),
      });
      await tester.binding.setSurfaceSize(const Size(400, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (name, params) async {
          if (name == 'list_my_vehicles') return {'vehicles': []};
          expect(name, 'register_my_vehicle');
          expect(params, saved);
          return vehicle();
        },
      );
      await tester.pumpWidget(
        MaterialApp(home: NgoFleetPage(repository: repo)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Register vehicle'));
      await tester.pumpAndSettle();
      expect(find.text('Custom refrigerated van'), findsOneWidget);
      expect(find.text('Retry registration'), findsOneWidget);
      await tester.tap(find.text('Retry registration'));
      await tester.pumpAndSettle();
      expect(find.text('NGO vehicles'), findsOneWidget);
    },
  );

  testWidgets(
    'missing routing overview never treats claim cards as routing eligibility',
    (tester) async {
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (n, p) async {
          if (n == 'list_my_vehicles') return fleet();
          if (n == 'get_my_claim_cards_v2') {
            return [
              {
                'claim_id': 'claimed',
                'title': 'Claimed donation',
                'task_status': 'CONFIRMED',
              },
            ];
          }
          throw const PostgrestException(
            message: 'not deployed',
            code: 'PGRST202',
          );
        },
      );
      await tester.pumpWidget(
        MaterialApp(home: NgoRoutesPage(repository: repo)),
      );
      await tester.pumpAndSettle();
      expect(find.text('Claimed donation'), findsNothing);
      expect(find.text('Unable to load pickup routes.'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const Key('generate-route')),
        160,
      );
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('generate-route')))
            .onPressed,
        isNull,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'route actions disabled without backend authorization even if flags claim ready',
    (tester) async {
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (n, p) async => detail(authorized: false),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: NgoRouteDetailPage(
            routeId: 'synthetic-route',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('start-route')))
            .onPressed,
        isNull,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('real engine-shaped comparison stays advisory with ordered stops', (
    tester,
  ) async {
    const request = '00000000-0000-4000-8000-000000000001';
    const snapshot = '00000000-0000-4000-8000-000000000002';
    final candidate = {
      'ngo_id': 'synthetic-ngo',
      'snapshot_id': snapshot,
      'kind': 'ADVISORY_CANDIDATE',
      'dispatch_authority_issued': false,
      'methods': [
        for (final method in [
          'fcfs',
          'nearest_neighbour',
          'distance_only',
          'proposed',
        ])
          {
            'method': method,
            'validation': {
              'valid': true,
              'metrics': {
                'total_travel_km': 2,
                'total_route_minutes': 3,
                'served_count': 1,
                'unserved_count': 0,
              },
            },
            'plan': {
              'method': method,
              'dispatch_authority_issued': false,
              'routes': [
                {
                  'vehicle_id': 'synthetic-v',
                  'return_us': 180000000,
                  'end_node_id': '101',
                  'stops': [
                    {
                      'task_id': 'synthetic-task',
                      'road_node_id': '102',
                      'cumulative_load_kg': 10,
                    },
                  ],
                },
              ],
            },
          },
      ],
    };
    SharedPreferences.setMockInitialValues({
      'ngo_planning_request_synthetic-ngo': jsonEncode({
        'status': 'pending',
        'snapshot_id': snapshot,
        'request_id': request,
      }),
    });
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      rpc: (name, params) async {
        if (name == 'list_my_vehicles') {
          return fleet();
        }
        if (name == 'begin_my_routing_snapshot') {
          return {'ngo_id': 'synthetic-ngo', 'snapshot_id': 'snapshot'};
        }
        return {
          'ngo_id': 'synthetic-ngo',
          'contract': 'geolock.ngo-routing.v1',
          'authorization_enforced': true,
          'policy_id': 'policy',
          'eligible_tasks': [
            {'task_id': 'synthetic-task', 'load_kg': 10},
          ],
          'routes': [],
        };
      },
      planner: (_) async => throw StateError('Saved result must not plan'),
      savedPlanner: (_) async => {
        ...candidate,
        'saved_result_display_only': true,
      },
    );
    await tester.pumpWidget(MaterialApp(home: NgoRoutesPage(repository: repo)));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byTooltip('Route support'));
    await tester.tap(find.byTooltip('Route support'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('View saved route proposal'));
    await tester.tap(find.text('View saved route proposal'));
    await tester.pumpAndSettle();
    // The read succeeded: no failure message was shown.
    expect(find.byKey(const Key('route-support-message')), findsNothing);
    // Route Support is a lazily built list; the proposal renders below the
    // summary and its collapsed Technical details, so scroll to it.
    final savedNotice = find.text(
      'Saved proposal. Eligibility and departure must be checked again before authorization.',
    );
    await tester.scrollUntilVisible(
      savedNotice,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(savedNotice, findsOneWidget);
    expect(find.textContaining('distance_only'), findsNothing);
    expect(find.textContaining('nearest_neighbour'), findsNothing);
    expect(find.textContaining('fcfs'), findsNothing);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('proposed-stop-0-0')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Stop 1'), findsOneWidget);
    expect(find.text('Request database authorization'), findsNothing);
    expect(find.text('Choose departure time'), findsNothing);
    expect((await repo.pendingPlanning())['status'], 'pending');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('authorization display expires and disables pickup actions', (
    tester,
  ) async {
    final repo = NgoRoutingRepository(
      identity: () => 'synthetic-ngo',
      rpc: (n, p) async => detail(),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: NgoRouteDetailPage(routeId: 'synthetic-route', repository: repo),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('start-route')))
          .onPressed,
      isNotNull,
    );
    await tester.pump(const Duration(seconds: 31));
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('start-route')))
          .onPressed,
      isNull,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'revoked authorization between display and click prevents dispatch',
    (tester) async {
      var reads = 0, writes = 0;
      final repo = NgoRoutingRepository(
        identity: () => 'synthetic-ngo',
        rpc: (n, p) async {
          if (n == 'get_my_authorized_route') {
            return detail(authorized: ++reads == 1);
          }
          if (n == 'get_my_claim_cards_v2') return [];
          writes++;
          return null;
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: NgoRouteDetailPage(
            routeId: 'synthetic-route',
            repository: repo,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('start-route')));
      await tester.pumpAndSettle();
      expect(writes, 0);
      expect(find.textContaining('Pickup is unavailable'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
