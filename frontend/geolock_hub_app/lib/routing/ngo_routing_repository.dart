import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../claim_card.dart';
import '../donation_reference.dart';
import '../supabase_config.dart';
import 'pickup_contact.dart';
import 'route_geometry.dart';
import 'routing_worker_client.dart';
import 'routing_feedback.dart';

typedef RpcCall =
    Future<Object?> Function(String name, Map<String, dynamic> params);
typedef PlanCall = Future<Object?> Function(Map<String, dynamic> body);

Map<String, dynamic> routingObject(Object? value) {
  if (value is! Map) throw const FormatException('Invalid backend response.');
  return Map<String, dynamic>.from(value);
}

List<Map<String, dynamic>> routingRows(Object? value) {
  if (value is! List) throw const FormatException('Invalid backend list.');
  return value.map(routingObject).toList(growable: false);
}

String routingError(Object error) {
  if (error is RoutingRequestFailure) {
    if (error.contractDiagnostic?['validation_code'] ==
        'INVALID_ROUTE_HORIZON') {
      return 'The vehicle’s maximum route duration exceeds the planning horizon. '
          'Update the vehicle in Fleet and check this attempt in Route Support.';
    }
    return routingFailureMessage(error.code) ??
        (error.outcomeUnknown
            ? 'The route request outcome is not confirmed. Keep the saved request and check its outcome in troubleshooting.'
            : 'The routing service did not confirm this request. Review troubleshooting before trying again.');
  }
  if (error is PostgrestException) {
    final friendly = routingFailureMessage(error.message);
    if (friendly != null) return friendly;
    if (error.code == 'PGRST202' || error.code == '42883') {
      return 'Routing backend is not deployed. Fleet management is available separately.';
    }
    final messages = <String, String>{
      'VEHICLE_HAS_ACTIVE_ROUTE':
          'Vehicle is reserved. Finish or safely cancel its route first.',
      'VEHICLE_VERSION_CONFLICT':
          'Vehicle changed. Refresh and review before trying again.',
      'NGO_LOCATION_NOT_VERIFIED':
          'Verify your NGO operational depot before registering a vehicle.',
      'HANDOVER_NOT_CONFIRMED':
          'Confirm the physical handover before completing pickup.',
      'DATABASE_DISPATCH_AUTHORIZATION_REQUIRED':
          'Plan and authorize a managed route before starting pickup.',
      'OWNED_MANAGED_ROUTE_NOT_FOUND':
          'This route is unavailable for your signed-in NGO. Refresh your routes.',
      'STARTED_ROUTE_REQUIRES_RECONCILIATION':
          'Pickup has started. Resolve the claim through reconciliation before releasing its route.',
      'RESERVED_TASK_REQUIRES_RECONCILIATION':
          'This reserved pickup needs reconciliation. Open its claim details.',
    };
    return messages[error.message] ??
        'Database did not confirm the operation: ${error.message}';
  }
  if (error is StateError || error is FormatException) return '$error';
  return 'Request was not confirmed. Check your connection and refresh.';
}

/// Display only. Action permission always comes from a fresh protected read.
String routingDispatchMessage(Object? reason) => switch (reason) {
  'BEFORE_AUTHORIZED_DEPARTURE' =>
    'Pickup can start at the authorized departure time. Refresh when ready.',
  'PREVIOUS_PICKUP_UNRESOLVED' =>
    'The next pickup is blocked until the current handover is resolved.',
  'VEHICLE_AT_DEPOT_CHECKPOINT_REQUIRED' =>
    'A dispatched pickup was resolved without collection. Confirm the vehicle is back at the NGO depot before the next pickup.',
  'WHOLE_ROUTE_INTERRUPTION_REQUIRES_RECONCILIATION' =>
    'This route has an open interruption case. Pickups stay blocked until it is resolved.',
  'STOP_ORDER_REQUIRED' => 'Follow the stop order in this route.',
  'DISPATCH_SOURCE_STALE' ||
  'DISPATCH_AUTHORITY_STALE' ||
  'ROUTE_BINDING_DRIFT' =>
    'Route inputs changed. Refresh; unresolved pickups may require reconciliation.',
  // Applies to legacy (whole-horizon) and per-task routes; Remove from route
  // is offered by the backend only where a protected detachment is allowed.
  'DISPATCH_WINDOW_OR_LEASE_EXPIRED' =>
    'A later pickup no longer fits its pickup window or claim lease deadline. If Remove from route is offered for it, remove that pickup, then continue.',
  'REMAINING_ROUTE_INFEASIBLE' =>
    'The remaining route no longer fits its pickup windows, claim leases or depot return time. If Remove from route is offered, remove a pickup, then continue.',
  _ => 'Pickup is unavailable. Refresh the route and review its claim details.',
};

/// Only owned RPCs; never direct fleet/route writes or a service-role key.
class NgoRoutingRepository {
  NgoRoutingRepository({
    required this._rpc,
    required this._identity,
    Stream<void>? identityChanges,
    this._planner,
    this.plannerReady,
    this.plannerDatabaseVerified,
    this.savedPlanner,
    this.combinedPlanner,
    this.authorizationReader,
    this.authorizationCapabilities,
    this.plannerConfigurationError,
    this.pickupPhotoUrl,
    this.readClaimReferences = false,
  }) : identityChanges = identityChanges ?? const Stream.empty();

  factory NgoRoutingRepository.live() {
    final client = Supabase.instance.client;
    const function = String.fromEnvironment('GEOLOCK_ROUTING_FUNCTION');
    const apiUrl = String.fromEnvironment('GEOLOCK_ROUTING_API_URL');
    final configurationError = RoutingWorkerClient.configurationErrorCode(
      apiUrl,
      environment: SupabaseConfig.environment,
    );
    if (kDebugMode) {
      debugPrint(
        'GeoLockRouting configuration=${configurationError ?? 'READY'}',
      );
    }
    final direct = configurationError == null
        ? RoutingWorkerClient(
            baseUrl: apiUrl.trim(),
            accessToken: () => client.auth.currentSession?.accessToken,
            expectedProjectRef: SupabaseConfig.projectRef,
          )
        : null;
    PlanCall? devCall(PlanCall? call) => call == null
        ? null
        : (body) {
            if (!SupabaseConfig.routingEnabled) {
              throw StateError('Routing is not enabled for this build.');
            }
            return call(body);
          };
    return NgoRoutingRepository(
      rpc: (name, params) async {
        if (!SupabaseConfig.routingEnabled) {
          throw StateError('Routing is not enabled for this build.');
        }
        return client.rpc(name, params: params);
      },
      identity: () => client.auth.currentUser?.id,
      identityChanges: client.auth.onAuthStateChange.map((_) {}),
      readClaimReferences: true,
      pickupPhotoUrl: (path) => client.storage
          .from('geolock-donation-images')
          .createSignedUrl(path, 60),
      plannerConfigurationError: configurationError,
      plannerReady: direct?.checkReady,
      plannerDatabaseVerified: direct == null
          ? null
          : () => direct.databaseVerifiedAtStart,
      combinedPlanner: devCall(direct?.planAndAuthorize),
      authorizationReader: devCall(direct?.authorizationResult),
      authorizationCapabilities: devCall(direct?.authorizationCapabilities),
      savedPlanner: direct == null
          ? null
          : (body) async {
              if (!SupabaseConfig.routingEnabled) {
                throw StateError('Routing is not enabled for this build.');
              }
              return direct.savedResult(body);
            },
      planner: direct != null
          ? (body) async {
              if (!SupabaseConfig.routingEnabled) {
                throw StateError('Routing is not enabled for this build.');
              }
              return direct.plan(body);
            }
          : function.isEmpty
          ? null
          : (body) async {
              if (!SupabaseConfig.routingEnabled) {
                throw StateError('Routing is not enabled for this build.');
              }
              final response = await client.functions.invoke(
                function,
                body: body,
              );
              if (response.status != 200) {
                throw StateError('Planning service did not confirm a result.');
              }
              return response.data;
            },
    );
  }

  final RpcCall _rpc;
  final Future<String> Function(String path)? pickupPhotoUrl;

  /// Adds each claim's own `batch_id` / `donation_id` (from the owner-scoped
  /// `get_my_claim_references`) to the claim cards, so routing shows the same
  /// HB-/DN- references as My Claims. Display only; on by default for the live
  /// app. Injected test repositories opt in explicitly.
  final bool readClaimReferences;
  final String? plannerConfigurationError;
  String get plannerConfigurationMessage => switch (plannerConfigurationError) {
    'PLANNER_DEV_BUILD_REQUIRED' =>
      'Routing requires the DEV or KL/Selangor app build.',
    'PLANNER_URL_REJECTED' =>
      'The planner URL in this build is invalid or disallowed. Install a verified DEV routing build.',
    _ =>
      'The planner URL is missing from this build. Install a DEV build with GEOLOCK_ROUTING_API_URL configured.',
  };
  final String? Function() _identity;
  final PlanCall? _planner;
  final PlanCall? savedPlanner;
  final PlanCall? combinedPlanner,
      authorizationReader,
      authorizationCapabilities;
  Future<Map<String, dynamic>>? _combinedFlight;
  static final Set<String> _archivingOwners = {};
  static final Set<String> _planningOwners = {};
  static final Set<String> _retiringPlanningOwners = {};
  static final _planningUuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    caseSensitive: false,
  );
  String? _combinedSignature;
  final Future<void> Function()? plannerReady;

  /// What the last health check reported about the worker's startup database
  /// verification (null: not reported). Never opens a database session.
  final bool? Function()? plannerDatabaseVerified;
  final Stream<void> identityChanges;
  String? get identity => _identity();
  Future<Object?> coordinationRpc(String name, Map<String, dynamic> params) {
    if (!{
      'get_my_coordination_receipt',
      'confirm_my_route_depot_checkpoint',
    }.contains(name)) {
      throw StateError('Unsupported vehicle coordination operation.');
    }
    return _call(name, params);
  }

  bool get planningConfigured => _planner != null;
  bool get canCheckPlanner => plannerReady != null;
  bool get canReadSavedPlanning => savedPlanner != null;
  bool get combinedPlanningConfigured =>
      combinedPlanner != null &&
      authorizationReader != null &&
      authorizationCapabilities != null;

  Future<Map<String, dynamic>> routeOperation() async {
    final owner = identity;
    if (owner == null) return {};
    final prefs = await SharedPreferences.getInstance();
    final text = prefs.getString('ngo_route_operation_$owner');
    if (identity != owner) throw StateError('Account changed.');
    return text == null ? {} : routingObject(jsonDecode(text));
  }

  /// Only this durable phase proves no snapshot/business RPC was attempted.
  static bool isFinishedPreflight(Map<String, dynamic> operation) =>
      operation['status'] == 'blocked' &&
      operation['phase'] == 'preflight' &&
      operation['intent'] == 'GENERATE_AND_AUTHORIZE' &&
      operation['snapshot_id'] == null &&
      operation['authorization'] == null &&
      operation['authorization_request_id'] == null;

  /// Reopening a page may read a receipt, never resume planning or authorization.
  Future<Map<String, dynamic>> restoreRouteOperation() async {
    final operation = await routeOperation();
    if (operation['snapshot_id'] is String && authorizationReader != null) {
      try {
        final result = await reconcileRouteOperation();
        if (result['kind'] == 'DATABASE_AUTHORIZATION_RECEIPT') {
          await _finishRouteOperation(allowCombinedFlight: false);
        }
      } catch (_) {
        // Receipt/archive failure is not proof of rollback. Keep every ID and
        // leave the existing manual recovery action available.
      }
    }
    return routeOperation();
  }

  Future<void> _saveOperation(String owner, Map<String, dynamic> value) async {
    final prefs = await SharedPreferences.getInstance();
    if (identity != owner ||
        !await prefs.setString(
          'ngo_route_operation_$owner',
          jsonEncode(value),
        )) {
      throw StateError(
        'Cannot preserve the route operation. No new operation should be sent.',
      );
    }
  }

  Future<Map<String, dynamic>> generateAndAuthorize(
    List<String> vehicles,
    String requestId,
    String policyId,
  ) {
    if (_archivingOwners.contains(identity)) {
      return Future.error(
        StateError('Authorization history is being verified.'),
      );
    }
    final selected = vehicles.toSet().toList()..sort();
    final signature = jsonEncode([identity, selected, policyId]);
    if (_combinedFlight != null) {
      if (signature != _combinedSignature) {
        return Future.error(StateError('Another route operation is pending.'));
      }
      return _combinedFlight!;
    }
    _combinedSignature = signature;
    final future = _startRouteOperation(selected, requestId, policyId);
    _combinedFlight = future;
    return future.whenComplete(() {
      _combinedFlight = null;
      _combinedSignature = null;
    });
  }

  Future<Map<String, dynamic>> _startRouteOperation(
    List<String> vehicles,
    String requestId,
    String policyId,
  ) async {
    final owner = identity;
    if (owner == null || vehicles.isEmpty || !combinedPlanningConfigured) {
      throw StateError('Combined routing is not configured.');
    }
    if ((await routeOperation()).isNotEmpty) {
      throw StateError(
        'Preserve the existing operation. Check its outcome or explicitly resume it.',
      );
    }
    final legacy = await pendingPlanning();
    if (needsPlanningReconciliation(legacy)) {
      throw StateError(
        'Reconcile the earlier uncertain planning request first.',
      );
    }
    final operation = <String, dynamic>{
      'request_id': requestId,
      'policy_id': policyId,
      'vehicle_ids': vehicles,
      'status': 'pending',
      'intent': 'GENERATE_AND_AUTHORIZE',
      'phase': 'preflight',
    };
    await _saveOperation(owner, operation);
    return _continueRouteOperation(owner, operation);
  }

  Future<Map<String, dynamic>> _continueRouteOperation(
    String owner,
    Map<String, dynamic> operation,
  ) async {
    try {
      final capability = _owned(
        await authorizationCapabilities!({
          'request_id': operation['request_id'],
        }),
        owner,
      );
      if (capability['contract'] != 'geolock.routing-auto-now.v1' ||
          capability['automatic_departure'] != true) {
        throw RoutingRequestFailure(
          'Automatic departure authority is unavailable',
          code: 'AUTOMATIC_AUTHORIZATION_CONTRACT_UNAVAILABLE',
          phase: 'preflight',
        );
      }
      if (capability['combined_generation_enabled'] != true) {
        throw RoutingRequestFailure(
          'Combined workflow is disabled',
          code: 'COMBINED_WORKFLOW_DISABLED',
          phase: 'preflight',
        );
      }
      if (plannerReady != null) await plannerReady!();
      if (operation['snapshot_id'] is! String) {
        operation = {...operation, 'phase': 'snapshot'};
        await _saveOperation(owner, operation);
        final snapshot = _owned(
          await _call('begin_my_routing_snapshot', {
            'p_request': operation['request_id'],
            'p_policy': operation['policy_id'],
            'p_vehicle_ids': operation['vehicle_ids'],
          }),
          owner,
        );
        if (snapshot['snapshot_id'] is! String) {
          throw const FormatException('Snapshot identity missing.');
        }
        operation = {...operation, 'snapshot_id': snapshot['snapshot_id']};
        await _saveOperation(owner, operation);
      }
      operation = {...operation, 'phase': 'combined'};
      await _saveOperation(owner, operation);
      final response = _owned(
        await combinedPlanner!({
          'request_id': operation['request_id'],
          'snapshot_id': operation['snapshot_id'],
          'authorize_on_success': true,
        }),
        owner,
      );
      if (response['kind'] == 'ADVISORY_CANDIDATE' &&
          response['outcome'] == 'INFEASIBLE' &&
          response['dispatch_authority_issued'] == false &&
          response['snapshot_id'] == operation['snapshot_id']) {
        await _saveOperation(owner, {
          ...operation,
          'status': 'infeasible',
          'infeasible_response': response,
        });
        return response;
      }
      final accepted = await _acceptAuthorization(owner, operation, response);
      if (accepted['kind'] == 'DATABASE_AUTHORIZATION_RECEIPT') {
        // The receipt and recovery IDs are already durable. Archive this local
        // planning request only after the same safe receipt/binding checks used
        // by the manual action. This never changes the authorized route.
        try {
          await _finishRouteOperation(allowCombinedFlight: true);
        } catch (_) {
          // Keep returning the confirmed route. A failed archive leaves the
          // durable authorized operation for startup retry or manual recovery.
        }
      }
      return accepted;
    } catch (error) {
      final latest = await routeOperation();
      if (identity == owner && latest['status'] != 'authorized') {
        final known =
            operation['phase'] == 'preflight' ||
            error is PostgrestException ||
            (error is RoutingRequestFailure && !error.outcomeUnknown);
        await _saveOperation(owner, {
          ...operation,
          'status': known ? 'blocked' : 'authorization_unknown',
          'failure_stage': error is RoutingRequestFailure
              ? error.phase
              : operation['phase'] ?? 'unknown',
          'failure_code': error is RoutingRequestFailure
              ? error.code
              : operation['phase'] == 'preflight'
              ? 'ROUTING_PREFLIGHT_FAILED'
              : 'ROUTING_OUTCOME_UNKNOWN',
          if (error is RoutingRequestFailure && error.httpStatus != null)
            'failure_http_status': error.httpStatus,
          if (error is PostgrestException &&
              RegExp(r'^[A-Z][A-Z0-9_]{1,79}$').hasMatch(error.message))
            'failure_code': error.message,
        });
        if (!known &&
            operation['snapshot_id'] is String &&
            authorizationReader != null) {
          try {
            final reconciled = await reconcileRouteOperation();
            if (reconciled['kind'] == 'DATABASE_AUTHORIZATION_RECEIPT') {
              try {
                await _finishRouteOperation(allowCombinedFlight: true);
              } catch (_) {
                // Keep the confirmed route result and durable fallback record.
              }
              return reconciled;
            }
          } catch (_) {
            // Read-only reconciliation failed; never retry the uncertain write.
          }
        }
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _acceptAuthorization(
    String owner,
    Map<String, dynamic> operation,
    Map<String, dynamic> response,
  ) async {
    final receipt = routingObject(response['authorization']);
    final ids = receipt['route_ids'];
    if (response['kind'] != 'DATABASE_AUTHORIZATION_RECEIPT' ||
        response['snapshot_id'] != operation['snapshot_id'] ||
        response['request_id'] != operation['request_id'] ||
        receipt['snapshot_id'] != operation['snapshot_id'] ||
        receipt['departure_mode'] != 'AUTO_NOW' ||
        response['authorization_request_id'] is! String ||
        receipt['candidate_id'] is! String ||
        ids is! List ||
        ids.isEmpty ||
        ids.length > 20 ||
        ids.toSet().length != ids.length ||
        ids.any((id) => id is! String)) {
      throw const FormatException(
        'Database authorization receipt was not confirmed.',
      );
    }
    final recorded = operation['authorization'];
    if ((operation['authorization_request_id'] != null &&
            operation['authorization_request_id'] !=
                response['authorization_request_id']) ||
        (recorded is Map &&
            (recorded['candidate_id'] != receipt['candidate_id'] ||
                recorded['snapshot_id'] != receipt['snapshot_id'] ||
                jsonEncode(recorded['route_ids']) !=
                    jsonEncode(receipt['route_ids'])))) {
      throw const FormatException('Recorded authorization receipt changed.');
    }
    await _saveOperation(owner, {
      ...operation,
      'status': 'authorized',
      'authorization_request_id': response['authorization_request_id'],
      // Retain the complete originally recorded receipt, including audit refs.
      'authorization': recorded is Map
          ? Map<String, dynamic>.from(recorded)
          : receipt,
    });
    final routes = <Map<String, dynamic>>[];
    for (final id in ids) {
      final route = await detail(id as String);
      if (route['candidate_id'] != receipt['candidate_id'] ||
          route['snapshot_id'] != operation['snapshot_id']) {
        throw const FormatException('Authorized route binding mismatch.');
      }
      routes.add(route);
    }
    return {...response, 'routes': routes};
  }

  static bool _hasSavedAuthorization(Map<String, dynamic> operation) =>
      operation['status'] == 'authorized' ||
      operation['authorization'] != null ||
      operation['authorization_request_id'] != null;

  static bool hasTerminalRouteEvidence(
    Map<String, dynamic> operation,
    Map<String, dynamic> response,
  ) =>
      !_hasSavedAuthorization(operation) &&
      operation['request_id'] is String &&
      operation['snapshot_id'] is String &&
      response['request_id'] == operation['request_id'] &&
      response['snapshot_id'] == operation['snapshot_id'] &&
      response['kind'] == 'AUTHORIZATION_UNCONFIRMED' &&
      const {
        'INFEASIBLE',
        'REJECTED',
      }.contains(response['operation_terminal']) &&
      response['authorization'] == null &&
      response['route_ids'] == null &&
      response['dispatch_authority_issued'] != true;

  Future<Map<String, dynamic>> _readRouteOutcome(
    String owner,
    Map<String, dynamic> operation,
  ) async {
    final reader = authorizationReader;
    if (operation['request_id'] is! String ||
        operation['snapshot_id'] is! String ||
        reader == null) {
      throw StateError(
        'No confirmed snapshot ID. Resume only the original operation; never create a replacement.',
      );
    }
    final response = _owned(
      await reader({
        'request_id': operation['request_id'],
        'snapshot_id': operation['snapshot_id'],
      }),
      owner,
    );
    if (identity != owner) throw StateError('Account changed.');
    return response;
  }

  Future<Map<String, dynamic>> reconcileRouteOperation() async {
    final owner = identity;
    final operation = await routeOperation();
    if (owner == null) throw StateError('Sign in as an NGO.');
    final response = await _readRouteOutcome(owner, operation);
    if (response['kind'] == 'AUTHORIZATION_UNCONFIRMED' &&
        response['snapshot_id'] == operation['snapshot_id'] &&
        response['request_id'] == operation['request_id']) {
      if (hasTerminalRouteEvidence(operation, response)) {
        await _saveOperation(owner, {
          ...operation,
          'status': response['operation_terminal'] == 'REJECTED'
              ? 'rejected'
              : 'infeasible',
          'failure_code': response['failure_code'],
        });
      }
      return response;
    }
    return _acceptAuthorization(owner, operation, response);
  }

  Future<Map<String, dynamic>> resumeRouteOperation() async {
    final owner = identity;
    final operation = await routeOperation();
    if (owner == null ||
        !combinedPlanningConfigured ||
        operation['intent'] != 'GENERATE_AND_AUTHORIZE') {
      throw StateError('Original route operation unavailable.');
    }
    // This method is only invoked by an explicit Resume button. Always read first.
    if (operation['snapshot_id'] is String) {
      final result = await reconcileRouteOperation();
      if (result['kind'] == 'DATABASE_AUTHORIZATION_RECEIPT') {
        try {
          await _finishRouteOperation(allowCombinedFlight: false);
        } catch (_) {
          // Receipt remains saved; the page retains its manual recovery action.
        }
        return result;
      }
      if (result['operation_terminal'] != null) {
        throw StateError(
          'This operation ended. Reconcile and explicitly start another operation.',
        );
      }
    }
    if (operation['status'] == 'authorized') {
      throw StateError(
        'Authorization is recorded; refresh the existing route.',
      );
    }
    return _continueRouteOperation(owner, operation);
  }

  /// Archive a finished authorization REQUEST, not its still-active route.
  /// Only fresh owner-scoped receipt + protected route binding reads prove commit.
  Future<void> finishRouteOperation() =>
      _finishRouteOperation(allowCombinedFlight: false);

  /// Archive only an owned terminal attempt that was reviewed in Route Support.
  Future<void> finishTerminalRouteOperation({
    required String owner,
    required String requestId,
    required String snapshotId,
    required String terminal,
  }) => _finishRouteOperation(
    allowCombinedFlight: false,
    terminalAttempt: (
      owner: owner,
      requestId: requestId,
      snapshotId: snapshotId,
      terminal: terminal,
    ),
  );

  Future<void> _finishRouteOperation({
    required bool allowCombinedFlight,
    ({String owner, String requestId, String snapshotId, String terminal})?
    terminalAttempt,
  }) async {
    final owner = identity;
    if (owner == null ||
        (terminalAttempt != null && terminalAttempt.owner != owner) ||
        (_combinedFlight != null && !allowCombinedFlight) ||
        !_archivingOwners.add(owner)) {
      throw StateError('Operation is still pending.');
    }
    try {
      final operation = await routeOperation();
      if (operation.isEmpty) throw StateError('No operation to archive.');
      Map<String, dynamic>? terminalEvidence;
      if (terminalAttempt != null) {
        if (operation['request_id'] != terminalAttempt.requestId ||
            operation['snapshot_id'] != terminalAttempt.snapshotId ||
            _hasSavedAuthorization(operation)) {
          throw StateError(
            'The saved attempt changed or already has authorization.',
          );
        }
        final response = await _readRouteOutcome(owner, operation);
        if (!hasTerminalRouteEvidence(operation, response) ||
            response['operation_terminal'] != terminalAttempt.terminal) {
          throw StateError(
            'The outcome changed or could not be confirmed as terminal.',
          );
        }
        terminalEvidence = response;
      } else if (operation['snapshot_id'] is String) {
        final result = await reconcileRouteOperation();
        if (result['kind'] == 'DATABASE_AUTHORIZATION_RECEIPT') {
          final oldReceipt = operation['authorization'];
          final confirmed = routingObject(result['authorization']);
          // Never replace a previously recorded authorization with a different one.
          if ((operation['authorization_request_id'] != null &&
                  operation['authorization_request_id'] !=
                      result['authorization_request_id']) ||
              (oldReceipt is Map &&
                  (oldReceipt['candidate_id'] != confirmed['candidate_id'] ||
                      oldReceipt['snapshot_id'] != confirmed['snapshot_id'] ||
                      jsonEncode(oldReceipt['route_ids']) !=
                          jsonEncode(confirmed['route_ids'])))) {
            throw const FormatException(
              'Recorded authorization receipt changed.',
            );
          }
          // _acceptAuthorization already verified every owner-scoped route's
          // candidate/snapshot binding. Route completion is a separate lifecycle.
        } else if (!hasTerminalRouteEvidence(operation, result)) {
          throw StateError(
            'Authorization outcome remains uncertain. Preserve this operation.',
          );
        }
      } else if (!isFinishedPreflight(operation)) {
        throw StateError(
          'Snapshot outcome is uncertain. Resume only the original request.',
        );
      }
      final confirmed = await routeOperation();
      final activeEncoded = jsonEncode(confirmed);
      if (identity != owner ||
          confirmed['request_id'] != operation['request_id'] ||
          (terminalAttempt != null && activeEncoded != jsonEncode(operation))) {
        throw StateError('Operation changed. History was not archived.');
      }
      final prefs = await SharedPreferences.getInstance();
      final key =
          'ngo_route_operation_history_${owner}_${operation['request_id']}';
      final previous = prefs.getString(key);
      final encoded = terminalEvidence == null
          ? activeEncoded
          : jsonEncode({...confirmed, 'terminal_response': terminalEvidence});
      // Do not overwrite an earlier, different historical record.
      if (previous != null && previous != encoded) {
        throw StateError(
          'Existing history differs. Preserve both records for review.',
        );
      }
      if (identity != owner || !await prefs.setString(key, encoded)) {
        throw StateError('Cannot preserve authorization history.');
      }
      if (identity != owner ||
          jsonEncode(await routeOperation()) != activeEncoded ||
          !await prefs.remove('ngo_route_operation_$owner')) {
        throw StateError(
          'Cannot archive the finished operation. History retained.',
        );
      }
      // Never edit route execution journals, legacy planning history or DB state.
    } finally {
      _archivingOwners.remove(owner);
    }
  }

  Future<Map<String, dynamic>> readSavedPlanning({
    required Map<String, dynamic> expected,
  }) async {
    final owner = identity;
    final reader = savedPlanner;
    final saved = await pendingPlanning();
    final request = saved['request_id'];
    final snapshot = saved['snapshot_id'];
    if (owner == null || reader == null) {
      throw StateError('The saved-result reader is unavailable.');
    }
    if (request is! String || !_planningUuid.hasMatch(request)) {
      throw StateError('The saved planning request ID is missing or invalid.');
    }
    if (snapshot == null) {
      throw StateError('No snapshot ID was confirmed for this saved request.');
    }
    if (snapshot is! String || !_planningUuid.hasMatch(snapshot)) {
      throw StateError('The saved planning snapshot ID is invalid.');
    }
    if (!{
      'pending',
      'not_processed',
      'rejected',
      'candidate_ready',
      'infeasible',
    }.contains(saved['status'])) {
      throw StateError('The saved planning request has an unsupported status.');
    }
    if (identity != owner ||
        request != expected['request_id'] ||
        snapshot != expected['snapshot_id']) {
      throw StateError(
        'The saved planning request changed. Reopen Route Support.',
      );
    }
    final result = _owned(
      await reader({'request_id': request, 'snapshot_id': snapshot}),
      owner,
    );
    final current = await pendingPlanning();
    if (identity != owner ||
        current['request_id'] != request ||
        current['snapshot_id'] != snapshot ||
        current['status'] != saved['status']) {
      throw StateError(
        'The saved planning request changed. Reopen Route Support.',
      );
    }
    if (result['snapshot_id'] != snapshot ||
        result['kind'] != 'ADVISORY_CANDIDATE' ||
        result['dispatch_authority_issued'] != false ||
        result['saved_result_display_only'] != true) {
      throw const FormatException('Saved result identity was not confirmed.');
    }
    return result;
  }

  static bool needsPlanningReconciliation(Map<String, dynamic> planning) =>
      planning.isNotEmpty &&
      switch (planning['status']) {
        'candidate_ready' || 'infeasible' => false,
        'rejected' => planning['snapshot_id'] != null,
        _ => true,
      };

  /// A worker reported that its database was unavailable for this saved
  /// request: nothing uncertain was sent, so the same request and snapshot
  /// IDs may be sent again with [retrySavedPlanning]. Still blocks a new
  /// snapshot until it is resolved.
  static bool canRetrySavedPlanning(Map<String, dynamic> planning) =>
      planning['status'] == 'not_processed' &&
      planning['candidate_id'] == null &&
      planning['started_route_id'] == null &&
      planning['request_id'] is String &&
      _planningUuid.hasMatch(planning['request_id'] as String) &&
      planning['snapshot_id'] is String &&
      _planningUuid.hasMatch(planning['snapshot_id'] as String) &&
      planning['policy_id'] is String &&
      planning['vehicle_ids'] is List &&
      (planning['vehicle_ids'] as List).isNotEmpty &&
      (planning['vehicle_ids'] as List).every((id) => id is String);

  /// Server-proven terminal outcomes of `get_my_historical_planning_recovery`.
  /// EXPIRED_NO_COMMIT: no candidate, route or receipt after the horizon.
  /// EXPIRED_UNATTESTED: candidates exist but none was ever validated, and the
  /// horizon has passed, so PostgreSQL can no longer authorise any of them.
  /// Retirement is allowed only for these, and only from fresh server evidence;
  /// the device clock is never used.
  static const terminalHistoricalOutcomes = {
    'EXPIRED_NO_COMMIT',
    'EXPIRED_UNATTESTED',
  };

  static bool canCheckHistoricalPlanning(Map<String, dynamic> planning) =>
      {'pending', 'not_processed', 'rejected'}.contains(planning['status']) &&
      planning['request_id'] is String &&
      _planningUuid.hasMatch(planning['request_id'] as String) &&
      planning['snapshot_id'] is String &&
      _planningUuid.hasMatch(planning['snapshot_id'] as String);

  Future<Map<String, dynamic>> checkHistoricalPlanning({
    required String owner,
    required Map<String, dynamic> expected,
  }) async {
    final saved = await pendingPlanning();
    if (identity != owner ||
        !canCheckHistoricalPlanning(saved) ||
        jsonEncode(saved) != jsonEncode(expected) ||
        saved['candidate_id'] != null ||
        saved['started_route_id'] != null) {
      throw StateError('The saved planning request is unavailable or changed.');
    }
    final result = _owned(
      await _call('get_my_historical_planning_recovery', {
        'p_request': saved['request_id'],
        'p_snapshot': saved['snapshot_id'],
      }),
      owner,
    );
    if (result['contract'] != 'geolock.historical-planning-recovery.v1' ||
        result['ngo_id'] != owner ||
        result['request_id'] != saved['request_id'] ||
        result['snapshot_id'] != saved['snapshot_id'] ||
        !{
          'EXPIRED_NO_COMMIT',
          'EXPIRED_UNATTESTED',
          'UNCONFIRMED',
          'CANDIDATE_EXISTS',
          'COMMITTED_ROUTE',
        }.contains(result['outcome'])) {
      throw const FormatException('Historical planning outcome did not match.');
    }
    if (terminalHistoricalOutcomes.contains(result['outcome'])) {
      // Both times come from the server in the same response.
      final unattested = result['outcome'] == 'EXPIRED_UNATTESTED';
      final checked = DateTime.tryParse('${result['checked_at']}');
      final deadline = DateTime.tryParse('${result['horizon_end']}');
      final candidates = result['candidate_ids'];
      if (checked == null ||
          deadline == null ||
          !checked.isUtc ||
          !deadline.isUtc ||
          checked.isBefore(deadline) ||
          (unattested && !checked.isAfter(deadline)) ||
          candidates is! List ||
          (unattested
              ? candidates.isEmpty ||
                    !candidates.every(
                      (id) => id is String && _planningUuid.hasMatch(id),
                    )
              : candidates.isNotEmpty) ||
          ![
            result['attested_candidate_ids'],
            result['route_ids'],
            result['receipt_request_ids'],
          ].every((ids) => ids is List && ids.isEmpty)) {
        throw const FormatException(
          'Terminal planning evidence was incomplete.',
        );
      }
    }
    final current = await pendingPlanning();
    if (identity != owner || jsonEncode(current) != jsonEncode(saved)) {
      throw StateError('The saved planning request changed during the check.');
    }
    return result;
  }

  Future<void> retireHistoricalPlanning({
    required String owner,
    required Map<String, dynamic> expected,
  }) async {
    if (identity != owner ||
        _planningOwners.contains(owner) ||
        !_retiringPlanningOwners.add(owner)) {
      throw StateError('The saved planning request is busy or unavailable.');
    }
    try {
      final original = jsonEncode(expected);
      final originalRequest = routingObject(jsonDecode(original));
      final evidence = await checkHistoricalPlanning(
        owner: owner,
        expected: originalRequest,
      );
      if (!terminalHistoricalOutcomes.contains(evidence['outcome'])) {
        throw StateError('The planning outcome could not be confirmed.');
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final activeKey = 'ngo_planning_request_$owner';
      final historyKey =
          'ngo_planning_history_${owner}_${originalRequest['request_id']}';
      bool stillCurrent() =>
          identity == owner &&
          prefs.getString(activeKey) == original &&
          prefs.getString('ngo_route_operation_$owner') == null;
      final previous = prefs.getString(historyKey);
      if (!stillCurrent() ||
          (previous != null &&
              jsonEncode(
                    routingObject(jsonDecode(previous))['original_request'],
                  ) !=
                  original)) {
        throw StateError('The saved request or its history changed.');
      }
      final archive =
          previous ??
          jsonEncode({
            'original_request': originalRequest,
            'terminal_response': evidence,
          });
      if (previous == null && !await prefs.setString(historyKey, archive)) {
        await prefs.reload();
        throw StateError('Could not save the request history.');
      }
      await prefs.reload();
      if (!stillCurrent() ||
          prefs.getString(historyKey) != archive ||
          !await prefs.remove(activeKey)) {
        await prefs.reload();
        throw StateError(
          'Could not retire the matching request. History retained.',
        );
      }
    } finally {
      _retiringPlanningOwners.remove(owner);
    }
  }

  /// Health only (no snapshot, no planning RPC). Returns whether the worker
  /// reported verifying its database logins at startup (null: not reported).
  Future<bool?> checkPlannerConnection() async {
    if (plannerReady == null) {
      throw StateError('No direct planner health check is configured.');
    }
    await plannerReady!();
    return plannerDatabaseVerified?.call();
  }

  Future<Object?> _call(
    String name, [
    Map<String, dynamic> params = const {},
  ]) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final result = await _rpc(name, params);
    if (identity != owner) throw StateError('Account changed. Refresh.');
    return result;
  }

  /// Contact of the route's current pickup: the donor (household) or the
  /// community hub (hub batch). The database decides who may see it; any
  /// refusal throws. Memory only: never stored.
  Future<PickupContact> currentPickupContact(String route, String task) async {
    final rows = routingRows(
      await _call('get_my_current_pickup_contact', {
        'p_route': route,
        'p_task': task,
      }),
    );
    if (rows.length != 1 || rows.single['task_id'] != task) {
      throw const FormatException(
        'Pickup contact did not match the current stop.',
      );
    }
    return PickupContact.fromRow(rows.single);
  }

  /// Verified road geometry of an owned active route. The database decides
  /// which legs carry points (privacy and road-network drift); memory only.
  Future<RouteGeometry> routeGeometry(String routeId) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final row = _owned(
      await _call('get_my_route_geometry', {'p_route': routeId}),
      owner,
    );
    if (row['contract'] != routeGeometryContract ||
        row['route_id'] != routeId) {
      throw const FormatException('Route geometry did not match the route.');
    }
    return RouteGeometry.fromLegs(row['legs']);
  }

  /// Verified road geometry of an owned proposal, per vehicle ID.
  Future<Map<String, RouteGeometry>> candidateGeometry(String candidate) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final row = _owned(
      await _call('get_my_candidate_geometry', {'p_candidate': candidate}),
      owner,
    );
    if (row['contract'] != candidateGeometryContract ||
        row['candidate_id'] != candidate) {
      throw const FormatException('Route geometry did not match the proposal.');
    }
    return {
      for (final route in routingRows(row['routes']))
        if (route['vehicle_id'] case final String vehicle)
          vehicle: RouteGeometry.fromLegs(route['legs']),
    };
  }

  Map<String, dynamic> _owned(Object? value, String owner) {
    final row = routingObject(value);
    if ((!row.containsKey('ngo_id') && !row.containsKey('ngo_user_id')) ||
        (row.containsKey('ngo_id') && row['ngo_id'] != owner) ||
        (row.containsKey('ngo_user_id') && row['ngo_user_id'] != owner)) {
      throw const FormatException('Backend ownership mismatch.');
    }
    return row;
  }

  Future<Map<String, dynamic>> fleet() async {
    final owner = identity;
    final value = routingObject(await _call('list_my_vehicles'));
    for (final row in routingRows(value['vehicles'])) {
      _owned(row, owner!);
    }
    return value;
  }

  Future<Map<String, dynamic>> pendingRegistration() async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final prefs = await SharedPreferences.getInstance();
    if (identity != owner) throw StateError('Account changed.');
    final value = prefs.getString('ngo_vehicle_registration_$owner');
    return value == null ? {} : routingObject(jsonDecode(value));
  }

  Future<bool> hasVerifiedVehicleDepot() async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final profile = routingObject(await _call('get_my_profile'));
    if (identity != owner || profile['user_id'] != owner) {
      throw StateError('Account changed.');
    }
    return profile['role'] == 'NGO' && profile['location_status'] == 'VERIFIED';
  }

  Future<void> register(Map<String, dynamic> fields) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final prefs = await SharedPreferences.getInstance();
    if (identity != owner) throw StateError('Account changed.');
    final key = 'ngo_vehicle_registration_$owner';
    final saved = prefs.getString(key);
    final payload = saved == null
        ? <String, dynamic>{'p_request_id': const Uuid().v4(), ...fields}
        : routingObject(jsonDecode(saved));
    if (jsonEncode(Map.of(payload)..remove('p_request_id')) !=
        jsonEncode(fields)) {
      throw StateError(
        'Retry the saved registration before submitting a different vehicle.',
      );
    }
    if (!await prefs.setString(key, jsonEncode(payload))) {
      throw StateError('Cannot save the registration retry key.');
    }
    if (identity != owner) throw StateError('Account changed.');
    _owned(await _call('register_my_vehicle', payload), owner);
    await prefs.remove(key);
  }

  Future<void> updateVehicle(
    Map<String, dynamic> vehicle,
    Map<String, dynamic> fields,
  ) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    _owned(vehicle, owner);
    _owned(
      await _call('update_my_vehicle', {
        'p_vehicle_id': vehicle['vehicle_id'],
        'p_expected_version': vehicle['vehicle_version'],
        ...fields,
      }),
      owner,
    );
  }

  Future<void> availability(
    Map<String, dynamic> vehicle,
    bool available,
  ) async {
    _owned(vehicle, identity ?? '');
    await _call('set_my_vehicle_availability', {
      'p_vehicle_id': vehicle['vehicle_id'],
      'p_expected_version': vehicle['vehicle_version'],
      'p_available': available,
    });
  }

  Future<void> deactivate(Map<String, dynamic> vehicle) async {
    _owned(vehicle, identity ?? '');
    await _call('deactivate_my_vehicle', {
      'p_vehicle_id': vehicle['vehicle_id'],
      'p_expected_version': vehicle['vehicle_version'],
    });
  }

  Future<Map<String, dynamic>> overview() async {
    final owner = identity;
    final value = _owned(await _call('get_my_routing_overview'), owner!);
    if (value['contract'] != 'geolock.ngo-routing.v1') {
      throw const FormatException('Unsupported routing contract.');
    }
    routingRows(value['eligible_tasks']);
    routingRows(value['routes']);
    return value;
  }

  Future<List<Map<String, dynamic>>> claimedPickups() async {
    final cards = routingRows(await _call('get_my_claim_cards_v2'));
    if (!readClaimReferences) return cards;
    try {
      // Same merge as My Claims: a reference row is used only when its claim,
      // listing and pickup type all match the card. Cards (and every ID used
      // by route actions) stay unchanged when the read is unavailable.
      return mergeClaimReferences([
        for (final card in cards) Map<String, dynamic>.from(card),
      ], await _call('get_my_claim_references'));
    } catch (_) {
      return cards;
    }
  }

  /// Owned display reads only. A missing address never changes plan authority.
  Future<Map<String, Map<String, dynamic>>> pickupDescriptions(
    List<Map<String, dynamic>> tasks,
    List<Map<String, dynamic>> claimCards,
  ) async {
    final owner = identity;
    if (owner == null) return {};
    final cards = {
      for (final row in claimCards)
        if (row['claim_id'] is String) row['claim_id']: ClaimCard.fromJson(row),
    };
    final result = <String, Map<String, dynamic>>{};
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    for (final task in tasks.take(100)) {
      final remaining = deadline.difference(DateTime.now());
      if (identity != owner || remaining <= Duration.zero) break;
      final taskId = task['task_id'];
      final card = cards[task['claim_id']];
      if (taskId is! String ||
          card == null ||
          !card.isValidActive ||
          (task['listing_id'] != null &&
              task['listing_id'] != card.listingId) ||
          (task['source_type'] != null &&
              task['source_type'] != card.sourceType)) {
        continue;
      }
      try {
        final detail = routingObject(
          await _call('get_claimed_listing_detail', {
            'p_claim': card.claimId,
          }).timeout(
            remaining < const Duration(seconds: 2)
                ? remaining
                : const Duration(seconds: 2),
          ),
        );
        if (detail['claim_id'] != card.claimId ||
            detail['listing_id'] != card.listingId ||
            detail['source_type'] != card.sourceType) {
          continue;
        }
        final donationIds = detail['donation_ids'];
        result[taskId] = {
          'listing_id': card.listingId,
          'source_type': card.sourceType,
          'title': card.title,
          'pickup_address': detail['pickup_address'],
          if (card.sourceType == 'DIRECT_DONATION' &&
              donationIds is List &&
              donationIds.length == 1)
            'donation_id': donationIds.single,
          if (card.sourceType == 'HUB_BATCH' && detail['batch_id'] is String)
            'batch_id': detail['batch_id'],
        };
      } catch (_) {
        // Keep the validated plan and all actions independent of display reads.
      }
    }
    return identity == owner ? result : {};
  }

  Future<Map<String, dynamic>> detail(String routeId) async {
    final owner = identity;
    final row = _owned(
      await _call('get_my_authorized_route', {'p_route': routeId}),
      owner!,
    );
    if (row['route_id'] != routeId ||
        row['contract'] != 'geolock.ngo-routing.v1') {
      throw const FormatException('Invalid route identity.');
    }
    routingRows(row['stops']);
    return row;
  }

  Future<Map<String, dynamic>> plan(
    List<String> vehicles,
    String requestId,
    String policyId, {
    bool requireNewRequest = false,
  }) async {
    if (_planner == null) {
      throw StateError('Routing worker is not connected yet.');
    }
    final owner = identity;
    if (owner == null || vehicles.isEmpty) {
      throw StateError('Select an eligible NGO vehicle.');
    }
    if (_retiringPlanningOwners.contains(owner) ||
        !_planningOwners.add(owner)) {
      throw StateError('A planning request is already being checked or sent.');
    }
    try {
      return await _plan(
        owner,
        vehicles,
        requestId,
        policyId,
        requireNewRequest,
      );
    } finally {
      _planningOwners.remove(owner);
    }
  }

  Future<Map<String, dynamic>> _plan(
    String owner,
    List<String> vehicles,
    String requestId,
    String policyId,
    bool requireNewRequest,
  ) async {
    // Fail a broken ADB/phone connection BEFORE creating another DEV snapshot.
    // Health proves connectivity/project only, never NGO ownership or authority.
    if (plannerReady != null) await plannerReady!();
    final selected = vehicles.toSet().toList()..sort();
    var pending = await pendingPlanning();
    if (requireNewRequest && pending.isNotEmpty) {
      throw StateError(
        'The saved planning request changed. Check Route Support.',
      );
    }
    if (pending.isNotEmpty &&
        (pending['policy_id'] != policyId ||
            jsonEncode(pending['vehicle_ids']) != jsonEncode(selected))) {
      throw StateError(
        'A saved planning request uses different vehicles or policy. Reconcile it before starting another request.',
      );
    }
    pending = pending.isEmpty
        ? <String, dynamic>{
            'request_id': requestId,
            'policy_id': policyId,
            'vehicle_ids': selected,
            'status': 'pending',
          }
        : pending;
    if (pending['status'] == 'not_processed') {
      // Resending: from here the outcome is uncertain again until the worker
      // answers, so a crash or lost response keeps pending protection.
      pending = <String, dynamic>{...pending, 'status': 'pending'}
        ..remove('failure_code')
        ..remove('phase')
        ..remove('failure_http_status')
        ..remove('failure_transport_reason')
        ..remove('failure_diagnostic');
    }
    // Save BEFORE the mutating snapshot RPC: even a lost RPC response must reuse
    // its original request ID. Refresh/rebuild cannot silently mint duplicates.
    await _savePlanning(owner, pending);
    final savedRequest = pending['request_id'] as String;
    String phase = 'begin_my_routing_snapshot';
    late Map<String, dynamic> result;
    try {
      if (pending['snapshot_id'] is! String) {
        final snapshot = _owned(
          await _call('begin_my_routing_snapshot', {
            'p_request': savedRequest,
            'p_policy': policyId,
            'p_vehicle_ids': selected,
          }),
          owner,
        );
        if (snapshot['snapshot_id'] is! String ||
            (snapshot['snapshot_id'] as String).isEmpty) {
          throw const FormatException('Invalid snapshot identity.');
        }
        pending = {...pending, 'snapshot_id': snapshot['snapshot_id']};
        await _savePlanning(owner, pending);
      }
      phase = 'planner_http';
      final response = await _planner!({
        'request_id': savedRequest,
        'snapshot_id': pending['snapshot_id'],
      });
      phase = 'validate_planning_response';
      result = _owned(response, owner);
      _validatePlanningResult(result, pending['snapshot_id']);
    } catch (error) {
      final failure = error is RoutingRequestFailure
          ? error
          : RoutingRequestFailure(
              phase == 'begin_my_routing_snapshot'
                  ? 'Snapshot request was not confirmed. Keep the saved request ID'
                  : 'Planning result was not confirmed. Keep the saved request and snapshot IDs',
              code: error is PostgrestException
                  ? 'SNAPSHOT_REJECTED'
                  : phase == 'validate_planning_response'
                  ? 'PLANNER_RESPONSE_INVALID'
                  : 'PLANNING_OUTCOME_UNKNOWN',
              phase: phase,
              requestId: savedRequest,
              snapshotId: pending['snapshot_id'] is String
                  ? pending['snapshot_id'] as String
                  : null,
              outcomeUnknown: error is! PostgrestException,
            );
      if (identity == owner) {
        await _savePlanning(owner, {
          ...pending,
          'status': failure.outcomeUnknown
              ? 'pending'
              : databaseUnavailableCodes.contains(failure.code) &&
                    pending['snapshot_id'] is String
              ? 'not_processed'
              : 'rejected',
          'failure_code': failure.code,
          'phase': failure.phase,
          'failure_http_status': failure.httpStatus,
          'failure_transport_reason': failure.transportReason,
          'failure_diagnostic': ?failure.contractDiagnostic,
        });
      }
      if (phase == 'validate_planning_response' && error is FormatException) {
        rethrow;
      }
      throw failure;
    }
    if (identity != owner) throw StateError('Account changed.');
    await _savePlanning(owner, {
      ...pending,
      'status': result['outcome'] == 'INFEASIBLE'
          ? 'infeasible'
          : 'candidate_ready',
    });
    return result;
  }

  void _validatePlanningResult(
    Map<String, dynamic> result,
    Object? snapshotId,
  ) {
    if (result['kind'] != 'ADVISORY_CANDIDATE' ||
        result['dispatch_authority_issued'] != false ||
        result['snapshot_id'] != snapshotId) {
      throw const FormatException(
        'Planning output cannot grant dispatch authority.',
      );
    }
    final methods = routingRows(result['methods']);
    const currentMethods = {'fcfs', 'nearest_neighbour', 'proposed'};
    const legacyMethods = {...currentMethods, 'distance_only'};
    final methodNames = methods.map((method) => method['method']).toSet();
    final expectedMethods = methods.length == legacyMethods.length
        ? legacyMethods
        : currentMethods;
    if (methods.length != expectedMethods.length ||
        methodNames.length != expectedMethods.length ||
        !methodNames.containsAll(expectedMethods)) {
      throw const FormatException('Incomplete routing comparison.');
    }
    for (final method in methods) {
      final plan = routingObject(method['plan']);
      final validation = routingObject(method['validation']);
      routingObject(validation['metrics']);
      if (plan['dispatch_authority_issued'] != false ||
          plan['method'] != method['method']) {
        throw const FormatException('Invalid advisory route comparison.');
      }
      for (final route in routingRows(plan['routes'])) {
        if (route['return_us'] is! num || route['vehicle_id'] is! String) {
          throw const FormatException('Invalid route schedule.');
        }
        routingRows(route['stops']);
      }
    }
  }

  Future<Map<String, dynamic>> pendingPlanning() async {
    final owner = identity;
    if (owner == null) return {};
    final prefs = await SharedPreferences.getInstance();
    if (identity != owner) throw StateError('Account changed. Refresh.');
    final value = prefs.getString('ngo_planning_request_$owner');
    return value == null ? {} : routingObject(jsonDecode(value));
  }

  Future<void> _savePlanning(String owner, Map<String, dynamic> value) async {
    final prefs = await SharedPreferences.getInstance();
    if (identity != owner ||
        _retiringPlanningOwners.contains(owner) ||
        !await prefs.setString(
          'ngo_planning_request_$owner',
          jsonEncode(value),
        )) {
      throw StateError(
        'Cannot preserve the planning retry record. No new request should be sent.',
      );
    }
  }

  Future<void> clearFinishedPlanning() async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final pending = await pendingPlanning();
    if (pending.isEmpty) return;
    if (needsPlanningReconciliation(pending)) {
      throw StateError(
        'The previous outcome is unknown. Reconcile the saved request before discarding it.',
      );
    }
    final prefs = await SharedPreferences.getInstance();
    if (identity != owner ||
        !await prefs.setString(
          'ngo_planning_history_${owner}_${pending['request_id']}',
          jsonEncode(pending),
        ) ||
        identity != owner ||
        prefs.getString('ngo_planning_request_$owner') != jsonEncode(pending) ||
        !await prefs.remove('ngo_planning_request_$owner')) {
      throw StateError('Cannot clear the finished planning context.');
    }
  }

  // ── Option C Phase 1: Generate Route → review → Start Route ────────────────
  //
  // Generation calls only the advisory /v1/plan path (no authorization). The
  // attested candidate is held until the NGO presses Start Route, which calls
  // ONE protected RPC that authorises the candidate (backend AUTO_NOW time) and
  // dispatches its first stop in the same database transaction. The app never
  // calls start_pickup for that first stop.

  static const startContract = 'geolock.routing-authorize-start.v1';
  static const candidateStatusContract = 'geolock.routing-candidate-status.v1';

  /// Plan only. Returns the advisory comparison plus the backend validity
  /// status of its attested candidate. Never grants dispatch authority.
  Future<Map<String, dynamic>> generateRoute(
    List<String> vehicles,
    String requestId,
    String policyId,
  ) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    if ((await routeOperation()).isNotEmpty) {
      throw StateError(
        'Review the saved routing request in Route Support before generating another route.',
      );
    }
    final previous = await pendingPlanning();
    if (needsPlanningReconciliation(previous)) {
      throw StateError(
        'Check the saved planning request in Route Support before generating another route.',
      );
    }
    if (previous.isNotEmpty) {
      // Archives the finished advisory request locally; nothing is sent.
      await clearFinishedPlanning();
    }
    final result = await plan(
      vehicles,
      requestId,
      policyId,
      requireNewRequest: true,
    );
    return _finishGenerated(owner, result);
  }

  /// Try again after a worker reported its database unavailable. Resends the
  /// ORIGINAL saved request and snapshot IDs; never begins a new snapshot.
  /// A stale snapshot comes back as SNAPSHOT_STALE and the saved record is
  /// kept (as rejected) for Route Support instead of being cleared.
  Future<Map<String, dynamic>> retrySavedPlanning() async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    if ((await routeOperation()).isNotEmpty) {
      throw StateError(
        'Review the saved routing request in Route Support before trying again.',
      );
    }
    final saved = await pendingPlanning();
    if (!canRetrySavedPlanning(saved)) {
      throw StateError(
        'Only a saved request that was confirmed as not processed can be tried again.',
      );
    }
    final result = await plan(
      (saved['vehicle_ids'] as List).cast<String>(),
      saved['request_id'] as String,
      saved['policy_id'] as String,
    );
    return _finishGenerated(owner, result);
  }

  Future<Map<String, dynamic>> _finishGenerated(
    String owner,
    Map<String, dynamic> result,
  ) async {
    if (identity != owner) throw StateError('Account changed.');
    if (result['outcome'] == 'INFEASIBLE') return result;
    final candidate = result['candidate_id'];
    if (candidate is! String || result['validation_status'] != 'ATTESTED') {
      throw const FormatException(
        'The generated route was not independently validated.',
      );
    }
    final status = await candidateStatus(candidate);
    final pending = await pendingPlanning();
    await _savePlanning(owner, {...pending, 'candidate_id': candidate});
    return {...result, 'candidate_status': status};
  }

  /// Read-only, server-clock validity of a generated candidate.
  Future<Map<String, dynamic>> candidateStatus(String candidate) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final status = _owned(
      await _call('get_my_route_candidate_status', {'p_candidate': candidate}),
      owner,
    );
    if (status['contract'] != candidateStatusContract ||
        status['candidate_id'] != candidate ||
        status['valid_until'] is! String ||
        status['server_now'] is! String) {
      throw const FormatException('Route validity was not confirmed.');
    }
    return status;
  }

  String _startKey(String owner, String candidate) =>
      'ngo_route_start_${owner}_$candidate';

  /// Saved Start Route request for [candidate], if one was ever sent.
  Future<String?> savedStartRequest(String candidate) async {
    final owner = identity;
    if (owner == null) return null;
    final prefs = await SharedPreferences.getInstance();
    if (identity != owner) throw StateError('Account changed.');
    return prefs.getString(_startKey(owner, candidate));
  }

  Map<String, dynamic> _acceptStart(
    Object? value,
    String owner,
    String request,
    String candidate,
  ) {
    final receipt = _owned(value, owner);
    if (receipt['contract'] != startContract ||
        receipt['request_id'] != request ||
        receipt['candidate_id'] != candidate ||
        receipt['route_id'] is! String ||
        receipt['route_status'] != 'IN_PROGRESS' ||
        receipt['departure_mode'] != 'AUTO_NOW' ||
        receipt['started_task_id'] is! String) {
      throw const FormatException('Route start was not confirmed.');
    }
    return receipt;
  }

  /// Read-only receipt lookup for a saved Start Route request.
  Future<Map<String, dynamic>?> startReceipt(
    String request,
    String candidate,
  ) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final row = _owned(
      await _call('get_my_route_start_receipt', {'p_request': request}),
      owner,
    );
    if (row['request_id'] != request) {
      throw const FormatException('Route start receipt identity changed.');
    }
    if (row['outcome'] == 'NOT_FOUND') return null;
    if (row['outcome'] != 'FOUND') {
      throw const FormatException('Route start receipt was not confirmed.');
    }
    return _acceptStart(row['result'], owner, request, candidate);
  }

  /// Reopening the routes page may READ the receipt of a saved Start Route
  /// request (for example after an uncertain response), never send a start.
  Future<Map<String, dynamic>?> restoreRouteStart() async {
    final owner = identity;
    if (owner == null) return null;
    final pending = await pendingPlanning();
    final candidate = pending['candidate_id'];
    if (candidate is! String) return null;
    final request = await savedStartRequest(candidate);
    if (request == null) return null;
    final receipt = await startReceipt(request, candidate);
    if (receipt == null || identity != owner) return null;
    return _finishStart(owner, receipt);
  }

  Future<Map<String, dynamic>>? _startFlight;
  String? _startFlightCandidate;

  /// Explicit Start Route. One protected RPC authorises the candidate and
  /// starts its first stop atomically. The request ID is saved before sending;
  /// a lost response is recovered from the read-only receipt or by replaying
  /// the SAME request ID, which the backend answers without a second dispatch.
  Future<Map<String, dynamic>> authorizeAndStart(String candidate) {
    if (_startFlight != null) {
      if (_startFlightCandidate != candidate) {
        return Future.error(StateError('Another route start is pending.'));
      }
      return _startFlight!;
    }
    _startFlightCandidate = candidate;
    final future = _authorizeAndStart(candidate);
    _startFlight = future;
    return future.whenComplete(() {
      _startFlight = null;
      _startFlightCandidate = null;
    });
  }

  Future<Map<String, dynamic>> _authorizeAndStart(String candidate) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final prefs = await SharedPreferences.getInstance();
    final key = _startKey(owner, candidate);
    final saved = prefs.getString(key);
    if (saved != null) {
      final prior = await startReceipt(saved, candidate);
      if (prior != null) return _finishStart(owner, prior);
    }
    final request = saved ?? const Uuid().v4();
    if (identity != owner || !await prefs.setString(key, request)) {
      throw StateError(
        'Cannot preserve the route start request. Nothing sent.',
      );
    }
    try {
      final receipt = _acceptStart(
        await _call('authorize_and_start_my_route', {
          'p_request': request,
          'p_candidate': candidate,
        }),
        owner,
        request,
        candidate,
      );
      return _finishStart(owner, receipt);
    } on PostgrestException {
      // A database rejection rolled the whole transaction back: no route was
      // authorised and no stop dispatched. Keep the request ID; replaying it is
      // safe and returns the same typed rejection or the original receipt.
      rethrow;
    } catch (error) {
      // Transport/parse failure: the transaction may have committed.
      if (identity != owner) rethrow;
      try {
        final recovered = await startReceipt(request, candidate);
        if (recovered != null) return _finishStart(owner, recovered);
      } catch (_) {
        // Fall through: the saved request ID is kept for a safe replay.
      }
      throw RoutingRequestFailure(
        'Route start outcome is not confirmed',
        code: 'ROUTE_START_OUTCOME_UNKNOWN',
        phase: 'authorize_and_start',
        requestId: request,
        outcomeUnknown: true,
      );
    }
  }

  Future<Map<String, dynamic>> _finishStart(
    String owner,
    Map<String, dynamic> receipt,
  ) async {
    final pending = await pendingPlanning();
    if (pending['candidate_id'] == receipt['candidate_id']) {
      await _savePlanning(owner, {
        ...pending,
        'started_route_id': receipt['route_id'],
      });
      try {
        await clearFinishedPlanning();
      } catch (_) {
        // Archive is local bookkeeping only; the started route is confirmed.
      }
    }
    return receipt;
  }

  Future<List<String>> authorize(String candidate, DateTime departure) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final prefs = await SharedPreferences.getInstance();
    final iso = departure.toUtc().toIso8601String();
    final key = 'ngo_route_authorize_${owner}_${candidate}_$iso';
    final id = prefs.getString(key) ?? const Uuid().v4();
    if (!await prefs.setString(key, id) || identity != owner) {
      throw StateError('Cannot preserve route authorization retry.');
    }
    final result = routingObject(
      await _call('authorize_my_routing_candidate', {
        'p_request': id,
        'p_candidate': candidate,
        'p_depart_at': iso,
      }),
    );
    final ids = result['route_ids'];
    if (result['candidate_id'] != candidate ||
        ids is! List ||
        ids.isEmpty ||
        ids.any((v) => v is! String)) {
      throw const FormatException(
        'Database did not return authorized route IDs.',
      );
    }
    // Keep the key: a lost response or repeated tap must not issue new bookings.
    return ids.cast<String>();
  }

  Future<void> pickup(
    String routeId,
    String taskId, {
    required bool complete,
    Future<void> Function()? beforeMutation,
  }) async {
    final row = await detail(
      routeId,
    ); // fresh backend confirmation before mutation
    final stops = routingRows(
      row['stops'],
    ).where((s) => s['task_id'] == taskId).toList();
    if (row['authorization_confirmed'] != true ||
        stops.length != 1 ||
        stops.single[complete ? 'can_complete' : 'can_start'] != true) {
      throw StateError(
        complete
            ? 'Pickup completion is blocked. Refresh the claim; lease expiry or reconciliation may require review.'
            : routingDispatchMessage(row['dispatch_block_reason']),
      );
    }
    // Optional local durable execution journal; never replaces protected checks.
    if (beforeMutation != null) await beforeMutation();
    await _call(complete ? 'complete_pickup' : 'start_pickup', {
      'p_claim': stops.single['claim_id'],
      if (complete) 'p_handover_confirmed': true,
    });
  }

  /// Phase 2: protected detachment of one never-started, infeasible stop.
  /// The request ID is saved before sending and reused until a receipt is
  /// confirmed; the backend replays a committed detachment for the same ID.
  Future<Map<String, dynamic>> detachStop(String routeId, String taskId) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final row = await detail(routeId); // fresh protected read before mutation
    final stops = routingRows(
      row['stops'],
    ).where((s) => s['task_id'] == taskId).toList();
    final prefs = await SharedPreferences.getInstance();
    final key = 'ngo_route_detach_${owner}_${routeId}_$taskId';
    final saved = prefs.getString(key);
    if (saved == null &&
        (row['authorization_confirmed'] != true ||
            stops.length != 1 ||
            stops.single['can_detach'] != true)) {
      throw StateError('The backend has not allowed removing this pickup.');
    }
    final request = saved ?? const Uuid().v4();
    if (identity != owner || !await prefs.setString(key, request)) {
      throw StateError('Cannot preserve the removal request. Nothing sent.');
    }
    late final Object? raw;
    try {
      raw = await _call('detach_my_unstarted_stop', {
        'p_route': routeId,
        'p_task': taskId,
        'p_request': request,
      });
    } on PostgrestException {
      rethrow; // rolled back; the saved ID stays safe to replay
    } catch (_) {
      throw RoutingRequestFailure(
        'Pickup removal outcome is not confirmed',
        code: 'STOP_DETACH_OUTCOME_UNKNOWN',
        phase: 'detach_stop',
        requestId: request,
        outcomeUnknown: true,
      );
    }
    final receipt = _owned(raw, owner);
    if (receipt['contract'] != 'geolock.routing-detach-stop.v1' ||
        receipt['request_id'] != request ||
        receipt['route_id'] != routeId ||
        receipt['task_id'] != taskId ||
        receipt['claim_status'] != 'ACTIVE') {
      throw const FormatException('Pickup removal was not confirmed.');
    }
    await prefs.remove(key);
    return receipt;
  }

  /// Saved (possibly uncertain) removal request for a stop, if any.
  Future<String?> pendingDetach(String routeId, String taskId) async {
    final owner = identity;
    if (owner == null) return null;
    final prefs = await SharedPreferences.getInstance();
    if (identity != owner) throw StateError('Account changed.');
    return prefs.getString('ngo_route_detach_${owner}_${routeId}_$taskId');
  }

  Future<void> deferPickup(
    String routeId,
    String taskId, {
    required String requestId,
    Future<void> Function()? beforeMutation,
  }) async {
    final row = await detail(routeId);
    final stops = routingRows(
      row['stops'],
    ).where((s) => s['task_id'] == taskId);
    if (row['authorization_confirmed'] != true ||
        stops.length != 1 ||
        stops.single['can_defer'] != true) {
      throw StateError('The backend has not authorized deferring this pickup.');
    }
    if (beforeMutation != null) await beforeMutation();
    await _call('defer_my_pickup_for_reconciliation', {
      'p_claim': stops.single['claim_id'],
      'p_request': requestId,
    });
  }

  static const unsuccessfulPickupContract =
      'geolock.unsuccessful-pickup-report.v1';

  /// Reports that the route's current dispatched pickup could not be collected.
  /// The database opens early reconciliation and records the NGO's NO-handover
  /// statement; nothing is released until the donor or hub admin agrees. The
  /// request ID is saved first so an uncertain outcome is retried with the same
  /// ID (the database replays its receipt).
  Future<Map<String, dynamic>> reportUnsuccessfulPickup(
    String routeId,
    String taskId,
    String reason,
  ) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in as an NGO.');
    final prefs = await SharedPreferences.getInstance();
    final keyPrefix = 'ngo_unsuccessful_report_${owner}_';
    String? claim;
    String? request;
    for (final key in prefs.getKeys().where((k) => k.startsWith(keyPrefix))) {
      final saved = routingObject(jsonDecode(prefs.getString(key) ?? '{}'));
      if (saved['route_id'] == routeId &&
          saved['task_id'] == taskId &&
          saved['reason'] == reason &&
          saved['request_id'] is String) {
        claim = key.substring(keyPrefix.length);
        request = saved['request_id'] as String;
      }
    }
    if (request == null) {
      final row = await detail(routeId);
      final stops = routingRows(
        row['stops'],
      ).where((s) => s['task_id'] == taskId).toList();
      if (row['authorization_confirmed'] != true ||
          stops.length != 1 ||
          stops.single['task_status'] != 'DISPATCHED' ||
          stops.single['can_complete'] != true ||
          stops.single['claim_id'] is! String) {
        throw StateError('Only the current dispatched pickup can be reported.');
      }
      claim = stops.single['claim_id'] as String;
      request = const Uuid().v4();
      await prefs.setString(
        '$keyPrefix$claim',
        jsonEncode({
          'route_id': routeId,
          'task_id': taskId,
          'reason': reason,
          'request_id': request,
        }),
      );
    }
    if (identity != owner) throw StateError('Account changed. Refresh.');
    final Map<String, dynamic> result;
    try {
      result = routingObject(
        await _call('report_my_unsuccessful_pickup', {
          'p_claim': claim,
          'p_reason': reason,
          'p_request': request,
        }),
      );
    } on PostgrestException catch (error) {
      // A definite database refusal: nothing was recorded, forget the request.
      if (error.code == 'P0001') await prefs.remove('$keyPrefix$claim');
      rethrow;
    }
    if (result['contract'] != unsuccessfulPickupContract ||
        result['claim_id'] != claim ||
        result['task_id'] != taskId ||
        result['released'] != false) {
      throw const FormatException('Unsuccessful pickup receipt mismatch.');
    }
    await prefs.remove('$keyPrefix$claim');
    return result;
  }

  Future<Map<String, dynamic>> deferredPickupReceipt(String requestId) async {
    final value = routingObject(
      await _call('get_my_deferred_pickup_receipt', {'p_request': requestId}),
    );
    if (value['request_id'] != requestId) {
      throw const FormatException('Deferral receipt request identity changed.');
    }
    return value;
  }

  Future<String?> pendingMixedRouteClosure(String routeId) async {
    final owner = identity;
    if (owner == null) return null;
    final prefs = await SharedPreferences.getInstance();
    if (identity != owner) throw StateError('Sign-in changed.');
    return prefs.getString('ngo_mixed_route_close_${owner}_$routeId');
  }

  Future<void> close(String routeId) async {
    final owner = identity;
    if (owner == null) throw StateError('Sign in before closing the route.');
    final prefs = await SharedPreferences.getInstance();
    final key = 'ngo_mixed_route_close_${owner}_$routeId';
    final saved = prefs.getString(key);
    if (saved != null) {
      final receipt = routingObject(
        await _call('get_my_mixed_route_close_receipt', {'p_request': saved}),
      );
      if (identity != owner) throw StateError('Sign-in changed.');
      if (receipt['found'] == true &&
          receipt['request_id'] == saved &&
          receipt['route_id'] == routeId &&
          receipt['result'] is Map &&
          routingObject(receipt['result'])['request_id'] == saved &&
          routingObject(receipt['result'])['route_status'] == 'ABANDONED') {
        await prefs.remove(key);
        return;
      }
      // The receipt RPC serializes with close_my_resolved_route on this exact
      // request id. Replaying this idempotent request cannot create a second
      // closure or silently replace the original operation.
      if (receipt['found'] != false || receipt['request_id'] != saved) {
        throw StateError('The saved route closure receipt is not confirmed.');
      }
      final row = await detail(routeId);
      if (identity != owner) throw StateError('Sign-in changed.');
      if (row['can_close'] != true ||
          (row['closure_outcome'] != 'ABANDONED' &&
              !{
                'NO_COLLECTION',
                'MIXED_OUTCOME',
              }.contains(row['closure_kind'])) ||
          row['authorization_confirmed'] != true) {
        throw StateError(
          'The saved closure is not currently authorized. Its request remains preserved.',
        );
      }
      final result = routingObject(
        await _call('close_my_resolved_route', {
          'p_route': routeId,
          'p_depot_return_confirmed': true,
          'p_request': saved,
        }),
      );
      if (result['request_id'] != saved ||
          result['route_id'] != routeId ||
          result['route_status'] != 'ABANDONED') {
        throw StateError(
          'The saved route closure result needs reconciliation.',
        );
      }
      await prefs.remove(key);
      return;
    }
    final row = await detail(routeId);
    if (row['can_close'] != true || row['authorization_confirmed'] != true) {
      throw StateError('Route still has unresolved pickups.');
    }
    if (row['closure_outcome'] != 'ABANDONED' &&
        !{'NO_COLLECTION', 'MIXED_OUTCOME'}.contains(row['closure_kind'])) {
      await _call('close_my_collected_route', {
        'p_route': routeId,
        'p_depot_return_confirmed': true,
      });
      return;
    }
    final request = const Uuid().v4();
    if (!await prefs.setString(key, request) || identity != owner) {
      throw StateError(
        'Unable to preserve the closure request. No write sent.',
      );
    }
    final result = routingObject(
      await _call('close_my_resolved_route', {
        'p_route': routeId,
        'p_depot_return_confirmed': true,
        'p_request': request,
      }),
    );
    if (result['request_id'] != request ||
        result['route_id'] != routeId ||
        result['route_status'] != 'ABANDONED') {
      throw StateError('The saved route closure result needs reconciliation.');
    }
    await prefs.remove(key);
  }

  Future<void> cancel(String routeId) async {
    final row = await detail(routeId);
    if (row['can_cancel'] != true || row['authorization_confirmed'] != true) {
      throw StateError('Route cannot be safely cancelled.');
    }
    await _call('cancel_my_unstarted_route', {'p_route': routeId});
  }
}
