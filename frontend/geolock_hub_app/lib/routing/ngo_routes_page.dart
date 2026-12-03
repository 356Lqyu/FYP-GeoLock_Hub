import 'claim_coordination.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:uuid/uuid.dart';
import '../claim_card.dart';
import 'ngo_fleet_page.dart';
import 'ngo_routing_repository.dart';
import 'other_claimed_pickups.dart';
import 'pickup_contact.dart';
import 'pickup_identity.dart';
import 'unsuccessful_pickup.dart';
import 'routing_page_support.dart';
import 'proposed_route_view.dart';
import 'routing_feedback.dart';
import 'routing_diagnostics_page.dart';
import 'route_display_formatters.dart';
import 'route_card_view.dart';
import 'route_execution_controller.dart';
import 'reconciliation_status.dart';
import 'routing_policy_display.dart';
import 'route_geometry.dart';
import 'stop_timing_labels.dart';
import '../ui/geolock_role_style.dart';
import '../ui/donation_card_content.dart';
import '../ui/pickup_type_badge.dart';

class NgoRoutesPage extends StatefulWidget {
  const NgoRoutesPage({
    super.key,
    this.repository,
    this.refreshSignal = 0,
    this.mapBuilder,
    this.notificationAction,
  });
  final NgoRoutingRepository? repository;
  final int refreshSignal;
  final RoutingMapBuilder? mapBuilder;
  final Widget? notificationAction;
  @override
  State<NgoRoutesPage> createState() => _NgoRoutesPageState();
}

class _NgoRoutesPageState extends NgoSessionPage<NgoRoutesPage> {
  @override
  NgoRoutingRepository? get injectedRepository => widget.repository;
  Map<String, dynamic>? _overview, _fleet;
  Map<String, Map<String, dynamic>> _routeDetails = {};
  Map<String, dynamic> _pendingPlanning = {};
  List<Map<String, dynamic>> _claims = [];
  bool _claimsVerified = false;
  Future<Map<String, Map<String, dynamic>>>? _pickupDescriptions;
  String? _plannerConnection;
  bool _plannerConnectionFailed = false;
  bool _checkingPlanner = false;
  int _plannerCheckVersion = 0;
  bool _generating = false;
  final _routesScroll = ScrollController();
  bool _initialHealthChecked = false;
  // Option C: generated (advisory, attested) route held until Start Route.
  Map<String, dynamic>? _generated;
  Map<String, dynamic>? _candidateStatus;

  /// Terminal Start Route rejection for the CURRENT generated candidate
  /// (`candidate_id`, `code`, `detail`). Survives the refresh that re-reads
  /// candidate status, because that status is clock-based and cannot see a
  /// claim that changed after planning. Cleared with the candidate.
  Map<String, String?>? _proposalRejection;
  bool _starting = false;
  Timer? _validityTicker;

  /// Incremented by every successful server read: geometry is re-read then.
  int _geometryEpoch = 0;
  DateTime? _validUntilLocal;
  late final _startExecutor = RouteExecutionController(repository);

  Future<void> _showSupport() async {
    final owner = repository.identity;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => RoutingDiagnosticsPage(
          repository: repository,
          operation: _routeOperation,
          planning: _pendingPlanning,
          initialHealth: _plannerConnection,
          initialHealthFailed: _plannerConnectionFailed,
          onConnectionChecked: (message, failed) {
            if (!mounted || repository.identity != owner) return;
            setState(() {
              _plannerCheckVersion++;
              _checkingPlanner = false;
              _plannerConnection = message;
              _plannerConnectionFailed = failed;
            });
          },
        ),
      ),
    );
    if (mounted) await reload();
  }

  Future<void> _openRoute(String routeId) async {
    final owner = repository.identity;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => NgoRouteDetailPage(
          routeId: routeId,
          repository: repository,
          mapBuilder: widget.mapBuilder,
          contactLoader: repository.currentPickupContact,
          routeGeometryLoader: repository.routeGeometry,
        ),
      ),
    );
    // Detail actions can change route status and release a vehicle. Re-read the
    // protected list instead of retaining the pre-navigation status/hold.
    if (mounted && owner == repository.identity) await reload();
  }

  Future<void> _dismissFinishedSetup() async {
    if (!NgoRoutingRepository.isFinishedPreflight(_routeOperation)) return;
    if (!await routingConfirm(
      context,
      'Dismiss interrupted setup?',
      'This setup stopped before a snapshot request. Its original record will be kept in local history. No route will be generated.',
    )) {
      return;
    }
    if (!mounted) return;
    await perform(repository.finishRouteOperation);
    if (mounted && error == null) await reload();
  }

  Future<void> _archiveAuthorization() async {
    if (!actionsEnabled || _routeOperation['status'] != 'authorized') return;
    if (!await routingConfirm(
      context,
      'Keep route history and allow new planning?',
      'The app will verify the committed authorization and save its history locally. '
          'The existing route, pickup records and vehicle reservation remain unchanged. '
          'No new route will be generated.',
    )) {
      return;
    }
    if (!mounted) return;
    await perform(repository.finishRouteOperation);
    if (mounted && error == null) await reload();
  }

  bool _vehicleAllowed(Map<String, dynamic> vehicle) =>
      vehicle['eligible_for_planning'] == true &&
      vehicleHorizonWarning(vehicle, _overview?['policy_id']) == null;

  Future<void> _checkPlannerConnection() async {
    if (_checkingPlanner) return;
    final version = ++_plannerCheckVersion;
    final owner = repository.identity;
    setState(() => _checkingPlanner = true);
    try {
      final verified = await repository.checkPlannerConnection();
      if (mounted &&
          version == _plannerCheckVersion &&
          repository.identity == owner) {
        setState(() {
          _plannerConnectionFailed = false;
          _plannerConnection = plannerConnectionMessage(verified);
        });
      }
    } catch (e) {
      if (mounted &&
          version == _plannerCheckVersion &&
          repository.identity == owner) {
        setState(() {
          _plannerConnectionFailed = true;
          _plannerConnection = routingError(e);
        });
      }
    } finally {
      if (mounted && version == _plannerCheckVersion) {
        setState(() => _checkingPlanner = false);
      }
    }
  }

  final Set<String> _selected = {};
  String _planRequest = const Uuid().v4();
  Map<String, dynamic> _routeOperation = {};
  @override
  void clearSessionData() {
    _overview = null;
    _routeDetails = {};
    _fleet = null;
    _claims = [];
    _claimsVerified = false;
    _pickupDescriptions = null;
    _pendingPlanning = {};
    _routeOperation = {};
    _plannerConnection = null;
    _plannerConnectionFailed = false;
    _plannerCheckVersion++;
    _checkingPlanner = false;
    _initialHealthChecked = false;
    _clearGenerated();

    _selected.clear();
  }

  void _clearGenerated() {
    _generated = null;
    _candidateStatus = null;
    _proposalRejection = null;
    _validityTicker?.cancel();
    _validityTicker = null;
    _validUntilLocal = null;
  }

  @override
  void dispose() {
    _routesScroll.dispose();
    _validityTicker?.cancel();
    super.dispose();
  }

  /// Display-only countdown. The offset comes from the backend clock
  /// (valid_until - server_now), so a wrong phone clock cannot extend it; the
  /// database re-checks the window with its own time when Start is pressed.
  void _armValidity(Map<String, dynamic> status) {
    _validityTicker?.cancel();
    // Phase 2: the backend's effective deadline (earliest of the 60-minute
    // validity window and each served claim's own lease/service limits).
    final until = DateTime.tryParse(
      '${status['effective_deadline'] ?? status['valid_until']}',
    );
    final now = DateTime.tryParse('${status['server_now']}');
    if (until == null || now == null) {
      _validUntilLocal = null;
      return;
    }
    _validUntilLocal = DateTime.now().add(until.difference(now));
    _validityTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  Duration? get _validityRemaining {
    final until = _validUntilLocal;
    if (until == null) return null;
    final left = until.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  String? get _startBlocker {
    final status = _candidateStatus;
    if (_generated == null || status == null) return null;
    if (status['started_route_id'] is String) {
      // A start this device sent (possibly with a lost response) is recovered
      // from its saved receipt; any other start is opened from the route list.
      if (status['saved_start'] == true) {
        return actionsEnabled
            ? null
            : 'Refresh to confirm the route is still valid.';
      }
      return 'This route was already started. Open it under Your pickup routes.';
    }
    if (_rejectedProposal != null) return proposalExpiredTitle;
    if (status['single_route'] != true) {
      return 'This plan needs more than one vehicle. Select one vehicle and generate again.';
    }
    if (status['expired'] == true || _validityRemaining == Duration.zero) {
      return deadlineExpiredMessage(status['deadline_reason']);
    }
    if (status['attested'] != true || status['startable'] != true) {
      return 'This route cannot be started. Generate a new route.';
    }
    if (!actionsEnabled) return 'Refresh to confirm the route is still valid.';
    return null;
  }

  /// The saved terminal rejection, only if it belongs to the shown candidate.
  Map<String, String?>? get _rejectedProposal {
    final rejection = _proposalRejection;
    final candidate = _generated?['candidate_id'];
    if (rejection == null || candidate is! String) return null;
    return rejection['candidate_id'] == candidate ? rejection : null;
  }

  /// Confirmed expiry: a terminal Start rejection, or the backend's own
  /// server-clock deadline (`expired`, mirrored by the countdown). An unknown
  /// network outcome or failed status read is never treated as expiry.
  bool get _proposalExpired {
    final status = _candidateStatus;
    if (_generated == null || status == null) return false;
    if (status['started_route_id'] is String) return false;
    if (_rejectedProposal != null) return true;
    if (status['contract'] != NgoRoutingRepository.candidateStatusContract) {
      return false;
    }
    return status['expired'] == true || _validityRemaining == Duration.zero;
  }

  @override
  void didUpdateWidget(covariant NgoRoutesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.refreshSignal != widget.refreshSignal) reload();
  }

  @override
  Future<Object?> fetch() async {
    if (repository.canCheckPlanner &&
        !_checkingPlanner &&
        (!_initialHealthChecked || _plannerConnectionFailed)) {
      _initialHealthChecked = true;
      // Auth-free GET only. Refresh can clear stale offline evidence without
      // touching the saved planning or authorization request.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _checkPlannerConnection();
      });
    }
    Map<String, dynamic>? fleet, overview;
    List<Map<String, dynamic>> claims = [];
    bool claimsVerified = false;
    await Future.wait([
      () async {
        try {
          fleet = await repository.fleet();
        } catch (e) {
          logNgoReadFailure('Route vehicles', e);
        }
      }(),
      () async {
        try {
          overview = await repository.overview();
        } catch (e) {
          logNgoReadFailure('Pickup routes', e);
        }
      }(),
      () async {
        try {
          // Always show owned lease evidence, including claims excluded from planning.
          claims = await repository.claimedPickups();
          claimsVerified = true;
        } catch (e) {
          // Missing display evidence must never become permission to plan.
          logNgoReadFailure('Claimed pickups', e);
        }
      }(),
    ]);
    return {
      'route_details': await loadRouteCardDetails(
        routingRows(overview?['routes'] ?? []),
        repository.detail,
      ),
      'fleet': fleet,
      'overview': overview,
      'claims': claims,
      'claims_verified': claimsVerified,
      'pending': await repository.pendingPlanning(),
      'operation': await repository.restoreRouteOperation(),
      'candidate_status': await _refreshCandidateStatus(),
      'restored_start_route': await _restoreStart(),
    };
  }

  Future<Map<String, dynamic>?> _refreshCandidateStatus() async {
    final candidate = _generated?['candidate_id'];
    if (candidate is! String) return null;
    try {
      return {
        ...await repository.candidateStatus(candidate),
        'saved_start': await repository.savedStartRequest(candidate) != null,
      };
    } catch (_) {
      return const {'startable': false};
    }
  }

  /// Read-only: adopt a start that committed while its response was lost.
  Future<String?> _restoreStart() async {
    try {
      final receipt = await repository.restoreRouteStart();
      if (receipt == null) return null;
      await _startExecutor.adoptAtomicStart(receipt);
      return receipt['route_id'] as String?;
    } catch (_) {
      // Receipt unavailable is not proof of rollback. The saved request is
      // kept; Start Route replays it, and the route list stays authoritative.
      return null;
    }
  }

  @override
  void received(Object? value) {
    final data = routingObject(value);
    _geometryEpoch++;
    if (_generated != null) {
      final status = data['candidate_status'];
      if (status is Map) {
        _candidateStatus = Map<String, dynamic>.from(status);
        _armValidity(_candidateStatus!);
      } else {
        _clearGenerated();
      }
    }
    _fleet = data['fleet'] as Map<String, dynamic>?;
    _overview = data['overview'] as Map<String, dynamic>?;
    _routeDetails = data['route_details'] as Map<String, Map<String, dynamic>>;
    _claims = routingRows(data['claims']);
    _claimsVerified = data['claims_verified'] == true;
    _pickupDescriptions = _claimsVerified
        ? repository.pickupDescriptions(_displayClaims, _claims)
        : null;
    _pendingPlanning = routingObject(data['pending'] ?? {});
    _routeOperation = routingObject(data['operation'] ?? {});
    final ids = routingRows(
      _fleet?['vehicles'] ?? [],
    ).where(_vehicleAllowed).map((v) => v['vehicle_id']);
    _selected.removeWhere((id) => !ids.contains(id));
    if (_pendingPlanning['vehicle_ids'] is List) {
      _selected.addAll(
        (_pendingPlanning['vehicle_ids'] as List).whereType<String>().where(
          ids.contains,
        ),
      );
    }
    // A refresh or auth change invalidates candidates and their request context.

    _planRequest = const Uuid().v4();
  }

  /// Generate Route: advisory planning + independent validation only.
  /// Nothing is authorised or dispatched until the NGO presses Start Route.
  Future<void> _generate() async {
    if (_generating || _starting || !actionsEnabled) return;
    setState(() {
      _generating = true;
      _clearGenerated();
    });
    try {
      await perform(() async {
        final result = await repository.generateRoute(
          _selected.toList()..sort(),
          _planRequest,
          _overview!['policy_id'] as String,
        );
        if (!mounted) return;
        if (result['outcome'] == 'INFEASIBLE') {
          setState(() => error = routingFailureMessage('INFEASIBLE'));
          return;
        }
        final status = routingObject(result['candidate_status']);
        setState(() {
          _generated = result;
          _candidateStatus = status;
          _armValidity(status);
        });
      });
      final pending = await repository.pendingPlanning();
      if (mounted) setState(() => _pendingPlanning = pending);
    } finally {
      if (mounted) {
        setState(() {
          _generating = false;
          _planRequest = const Uuid().v4();
        });
        if (error != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted &&
                _routesScroll.hasClients &&
                ModalRoute.of(context)?.isCurrent == true) {
              unawaited(
                _routesScroll.animateTo(
                  0,
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeOut,
                ),
              );
            }
          });
        }
      }
    }
  }

  /// Try again: resends the ORIGINAL saved request and snapshot IDs after a
  /// worker confirmed it did not process them. Never creates a snapshot.
  Future<void> _retrySavedPlanning() async {
    if (_generating || _starting || !_canRetrySaved) return;
    setState(() {
      _generating = true;
      _clearGenerated();
    });
    try {
      await perform(() async {
        final result = await repository.retrySavedPlanning();
        if (!mounted) return;
        if (result['outcome'] == 'INFEASIBLE') {
          setState(() => error = routingFailureMessage('INFEASIBLE'));
          return;
        }
        final status = routingObject(result['candidate_status']);
        setState(() {
          _generated = result;
          _candidateStatus = status;
          _armValidity(status);
        });
      });
    } finally {
      // Always re-read: the saved record is now pending, rejected, ready or
      // still not processed, and the banner must follow it.
      try {
        final pending = await repository.pendingPlanning();
        if (mounted) setState(() => _pendingPlanning = pending);
      } catch (_) {
        /* The next refresh re-reads the saved request. */
      }
      if (mounted) setState(() => _generating = false);
    }
  }

  bool get _notProcessedPlanning =>
      _pendingPlanning['status'] == 'not_processed';

  bool get _canRetrySaved =>
      _routeOperation.isEmpty &&
      NgoRoutingRepository.canRetrySavedPlanning(_pendingPlanning) &&
      repository.planningConfigured &&
      actionsEnabled;

  /// Start Route: one protected RPC authorises the generated route with the
  /// backend's current time and starts its first stop atomically. The first
  /// stop is never started again by the app.
  Future<void> _startRoute() async {
    final candidate = _generated?['candidate_id'];
    if (_starting || candidate is! String || _startBlocker != null) return;
    setState(() => _starting = true);
    String? routeId;
    try {
      await perform(() async {
        final Map<String, dynamic> receipt;
        try {
          receipt = await repository.authorizeAndStart(candidate);
        } on PostgrestException catch (rejection) {
          // A database rejection rolled the whole start back. Only codes that
          // are final for this candidate become "proposal expired"; anything
          // else (and every timeout/unknown outcome) keeps the existing path.
          if (!proposalTerminalRejections.contains(rejection.message)) {
            rethrow;
          }
          if (mounted) {
            setState(
              () => _proposalRejection = {
                'candidate_id': candidate,
                'code': rejection.message,
                'detail': rejection.details?.toString(),
              },
            );
          }
          return;
        }
        await _startExecutor.adoptAtomicStart(receipt);
        routeId = receipt['route_id'] as String;
      });
    } finally {
      if (mounted) setState(() => _starting = false);
    }
    if (!mounted) return;
    if (routeId == null) {
      // Keep the failure visible across the refresh that re-reads validity.
      final failure = error;
      await reload();
      if (mounted && failure != null) setState(() => error = failure);
      return;
    }
    setState(_clearGenerated);
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => NgoRouteDetailPage(
          routeId: routeId!,
          repository: repository,
          mapBuilder: widget.mapBuilder,
          contactLoader: repository.currentPickupContact,
          routeGeometryLoader: repository.routeGeometry,
        ),
      ),
    );
    if (mounted) await reload();
  }

  /// Confirmed-expiry notice. Generate New Route only plans (advisory
  /// /v1/plan with a fresh request ID); it never starts the new route.
  Widget _expiredProposalNotice(
    BuildContext context,
    Map<String, dynamic> status,
  ) {
    final rejection = _rejectedProposal;
    final code = rejection?['code'];
    final detail = rejection?['detail'];
    final deadlineReason = rejection == null ? status['deadline_reason'] : null;
    final reason = proposalExpiredReason(
      code: code,
      detail: detail,
      deadlineReason: deadlineReason,
    );
    return GeoNoticeCard(
      key: const Key('route-proposal-expired'),
      tone: GeoTone.danger,
      padding: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(proposalExpiredTitle, style: geoTitleStyle(context)),
            const SizedBox(height: 4),
            Text(
              proposalExpiredMessage(
                code: code,
                detail: detail,
                deadlineReason: deadlineReason,
              ),
              key: const Key('route-proposal-expired-message'),
            ),
            if (reason != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  reason,
                  key: const Key('route-proposal-expired-reason'),
                ),
              ),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const Key('generate-new-route'),
              onPressed:
                  !_generating && !_starting && _generationBlocker == null
                  ? _generate
                  : null,
              icon: const Icon(Icons.refresh),
              label: const Text('Generate New Route'),
            ),
            if (!_generating && _generationBlocker != null)
              Text(_generationBlocker!),
          ],
        ),
      ),
    );
  }

  Widget _generatedRouteCard(BuildContext context) {
    final candidate = _generated!;
    final status = _candidateStatus ?? const {};
    final proposed = routingRows(
      candidate['methods'],
    ).where((method) => method['method'] == 'proposed').firstOrNull;
    final plan = routingObject(proposed?['plan'] ?? {});
    final metrics = routingObject(
      routingObject(proposed?['validation'] ?? {})['metrics'] ?? {},
    );
    final routes = routingRows(plan['routes'] ?? []);
    final fleet = routingRows(_fleet?['vehicles'] ?? []);
    final vehicleLabels = {
      for (final vehicle in fleet)
        vehicle['vehicle_id']: vehicle['vehicle_label'],
    };
    final vehicles = [
      for (final route in routes)
        if ((vehicleLabels[route['vehicle_id']] ?? route['vehicle_id'])
            case final vehicle?)
          vehicle.toString(),
    ];
    final pickupCount = routes.isEmpty
        ? null
        : routes.fold<int>(
            0,
            (count, route) => count + routingRows(route['stops']).length,
          );
    final distance = metrics['total_travel_km'];
    final duration = metrics['total_route_minutes'];
    final startBy = routeMytTime(
      status['effective_deadline'] ?? status['valid_until'],
      missing: '',
    );
    final left = _validityRemaining;
    final limitedBy = deadlineReasonLabel(status['deadline_reason']);
    final blocker = _startBlocker;
    String two(int v) => v.toString().padLeft(2, '0');
    return Card(
      key: const Key('generated-route-card'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DonationCardContent(
              title: vehicles.isEmpty ? 'Generated route' : vehicles.join(', '),
              titleStyle: geoTitleStyle(context),
              badge: GeoStatusChip(
                status['started_route_id'] is String
                    ? 'Started'
                    : _proposalExpired
                    ? 'Expired'
                    : 'Proposed',
                tone: GeoTone.neutral,
              ),
              facts: {
                if (pickupCount != null) 'Pickup stops': '$pickupCount',
                if (distance is num && distance.isFinite)
                  'Distance': '${routeNumber(distance)} km',
                if (duration is num && duration.isFinite)
                  'Estimated duration': '${routeNumber(duration)} min',
              },
            ),
            const SizedBox(height: 8),
            Text(
              startBy.isEmpty
                  ? 'Validity unavailable. Refresh to verify.'
                  : 'Start by $startBy'
                        '${left == null ? '' : ' · ${left.inMinutes} min ${two(left.inSeconds % 60)} s left'}',
              key: const Key('generated-route-validity'),
            ),
            if (limitedBy != null)
              Text(
                limitedBy,
                key: const Key('generated-route-deadline-reason'),
              ),
            if (_proposalExpired)
              _expiredProposalNotice(context, status)
            else if (blocker != null)
              Text(blocker, key: const Key('start-route-blocker')),
            ExpansionTile(
              key: ValueKey('generated-details-${candidate['candidate_id']}'),
              tilePadding: EdgeInsets.zero,
              title: const Text('View Route Details'),
              children: [
                FutureBuilder(
                  future: _pickupDescriptions,
                  builder: (context, snapshot) => ProposedRouteView(
                    candidate: candidate,
                    fleet: fleet,
                    tasks: _displayClaims,
                    descriptions:
                        fresh &&
                            snapshot.connectionState == ConnectionState.done
                        ? snapshot.data ?? const {}
                        : const {},
                    photoResolver: fresh ? repository.pickupPhotoUrl : null,
                    mapBuilder: widget.mapBuilder,
                    // Not gated on `fresh`: that flag lapses 30 s after each
                    // read and on every app pause, which used to drop a
                    // still-valid path. Every geometry read is re-authorized
                    // by the database; it is re-read when the page re-reads
                    // the server, the account changes or the proposal
                    // expires (its deadline includes every claim's lease).
                    geometryLoader: candidate['candidate_id'] is String
                        ? () => repository.candidateGeometry(
                            candidate['candidate_id'] as String,
                          )
                        : null,
                    geometryKey:
                        '${repository.identity}|$_geometryEpoch|'
                        '$_proposalExpired',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const Key('start-generated-route'),
              onPressed: !_starting && blocker == null ? _startRoute : null,
              icon: _starting
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.play_arrow),
              label: Text(
                _starting
                    ? 'Starting route…'
                    : status['started_route_id'] is String
                    ? 'Open started route'
                    : 'Start Route',
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      GeoRoleTheme(child: _buildRolePage(context));

  bool get _hasPlanningActionError =>
      error != null &&
      (fresh ||
          _routeOperation.isNotEmpty ||
          NgoRoutingRepository.needsPlanningReconciliation(_pendingPlanning));

  bool get _canUseStatusActions =>
      !busy && !loading && !_generating && !_starting;

  bool get _plannerUnavailable =>
      _plannerConnectionFailed || !repository.planningConfigured;

  bool get _pendingAuthorization => const {
    'pending',
    'authorization_unknown',
  }.contains(_routeOperation['status']);

  bool get _pendingRouteRequest =>
      NgoRoutingRepository.needsPlanningReconciliation(_pendingPlanning) ||
      _pendingAuthorization;

  bool get _routeReadsFailed =>
      _overview == null ||
      _fleet == null ||
      (!fresh && error != null && !_hasPlanningActionError);

  bool get _showRouteStatus =>
      !loading &&
      (!busy || _generating || _starting) &&
      (_routeReadsFailed ||
          _plannerUnavailable ||
          _pendingRouteRequest ||
          _hasPlanningActionError ||
          !fresh);

  Widget _routeStatusBanner(BuildContext context) {
    if (loading || (busy && !_generating && !_starting)) {
      return const Padding(
        key: Key('route-setup-loading'),
        padding: EdgeInsets.symmetric(vertical: 8),
        child: LinearProgressIndicator(semanticsLabel: 'Checking route setup'),
      );
    }
    final pendingMessage = _routeOperation['status'] == 'authorization_unknown'
        ? 'Route authorization is unconfirmed. Check the saved request before planning again.'
        : 'Check the saved request before planning again.';
    final notProcessed = _notProcessedPlanning && _routeOperation.isEmpty
        ? notProcessedPlanningNotice(_pendingPlanning['failure_code'])
        : null;
    final stale =
        notProcessed == null &&
            _routeOperation.isEmpty &&
            _pendingPlanning['status'] == 'rejected' &&
            _pendingPlanning['failure_code'] == 'SNAPSHOT_STALE' &&
            NgoRoutingRepository.needsPlanningReconciliation(_pendingPlanning)
        ? stalePlanningNotice()
        : null;
    final savedNotice = notProcessed ?? stale;
    final (title, message, icon, tone) = savedNotice != null
        ? (
            savedNotice.$1,
            savedNotice.$2,
            notProcessed != null
                ? Icons.cloud_off_outlined
                : Icons.schedule_outlined,
            GeoTone.warning,
          )
        : switch ((_plannerUnavailable, _pendingRouteRequest)) {
            (true, true) => (
              'Planner unavailable · route request pending',
              pendingMessage,
              Icons.cloud_off_outlined,
              GeoTone.warning,
            ),
            (false, true) => (
              'Route request pending',
              pendingMessage,
              Icons.info_outline,
              GeoTone.info,
            ),
            _ when _routeReadsFailed => (
              'Unable to load pickup routes.',
              'Check your connection and refresh routes.',
              Icons.cloud_off_outlined,
              GeoTone.warning,
            ),
            (true, false) => (
              'Route planner unavailable',
              'The planner is temporarily unavailable. Please try again later.',
              Icons.cloud_off_outlined,
              GeoTone.warning,
            ),
            _ when !fresh => (
              'Route status needs refresh',
              'Check the latest route status before taking action.',
              Icons.refresh,
              GeoTone.info,
            ),
            _ when _hasPlanningActionError => (
              'Route request needs attention',
              '',
              Icons.info_outline,
              GeoTone.warning,
            ),
            _ => (null, '', Icons.info_outline, GeoTone.info),
          };
    if (title == null) return const SizedBox.shrink();
    final failure = _hasPlanningActionError ? error : null;
    final showRefresh =
        _routeReadsFailed ||
        failure != null ||
        (!_plannerUnavailable && !fresh);
    return GeoNoticeCard(
      key: const Key('route-status-banner'),
      tone: tone,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: tone),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  liveRegion: true,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: geoTitleStyle(context)),
                      const SizedBox(height: 2),
                      if (message.isNotEmpty)
                        Text(
                          message,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      if (_pendingRouteRequest && _routeReadsFailed)
                        const Text('Route status could not refresh.'),
                      if (failure != null)
                        Text(
                          _pickupRouteErrorMessage(failure),
                          key: const Key('routing-error'),
                        ),
                    ],
                  ),
                ),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    children: [
                      if (notProcessed != null)
                        TextButton(
                          key: const Key('route-retry-saved'),
                          onPressed: _canUseStatusActions && _canRetrySaved
                              ? _retrySavedPlanning
                              : null,
                          child: const Text('Try again'),
                        ),
                      if (showRefresh)
                        TextButton(
                          key: const Key('routes-refresh-notice'),
                          onPressed: _canUseStatusActions ? reload : null,
                          child: const Text('Refresh routes'),
                        ),
                      Tooltip(
                        message: 'Route support',
                        child: TextButton(
                          key: const Key('route-status-support'),
                          onPressed: _canUseStatusActions ? _showSupport : null,
                          child: const Text('Route support'),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _planningNotices() {
    final saved = _routeOperation.isNotEmpty;
    final pending = NgoRoutingRepository.needsPlanningReconciliation(
      _pendingPlanning,
    );
    final blocker = _generationBlocker;
    if (!_hasPlanningActionError &&
        !_generating &&
        !saved &&
        !pending &&
        actionsEnabled &&
        _displayClaims.isNotEmpty &&
        blocker != null &&
        repository.planningConfigured &&
        _overview?['policy_id'] != null) {
      return Text(blocker, key: const Key('routing-generation-blocker'));
    }
    return const SizedBox.shrink();
  }

  String _pickupRouteErrorMessage(String failure) {
    if (failure.startsWith('The route request outcome is not confirmed') ||
        failure.startsWith('Request was not confirmed.')) {
      return 'Request outcome is not confirmed. Refresh to check its status.';
    }
    if (failure.startsWith('Database did not confirm') ||
        failure.startsWith('Bad state:') ||
        failure.startsWith('FormatException')) {
      return 'Unable to confirm the route request. Check Route Support.';
    }
    return failure;
  }

  Widget _buildRolePage(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Pickup routes', overflow: TextOverflow.ellipsis),
      actions: [
        if (!_showRouteStatus)
          IconButton(
            tooltip: 'Route support',
            onPressed: busy ? null : _showSupport,
            icon: const Icon(Icons.help_outline),
          ),
        IconButton(
          tooltip: 'NGO vehicles',
          onPressed: () async {
            await Navigator.push<void>(
              context,
              MaterialPageRoute(
                builder: (_) => NgoFleetPage(repository: repository),
              ),
            );
            if (mounted) await reload();
          },
          icon: const Icon(Icons.directions_car_outlined),
        ),
        IconButton(
          tooltip: 'Refresh routes',
          onPressed: busy ? null : reload,
          icon: const Icon(Icons.refresh),
        ),
        ?widget.notificationAction,
      ],
    ),
    body: RefreshIndicator(
      onRefresh: reload,
      child: ListView(
        controller: _routesScroll,
        padding: const EdgeInsets.all(16),
        children: [
          _routeStatusBanner(context),
          const GeoSectionTitle('Vehicles'),
          if (_fleet?['fleet_outcome'] == 'NO_FEASIBLE_PLAN')
            Text(
              routingRows(_fleet?['vehicles'] ?? []).isEmpty
                  ? 'No registered vehicles. Register a vehicle with a verified depot.'
                  : 'No vehicle is eligible for new planning. Check existing routes, availability and depot verification.',
            ),
          for (final v in routingRows(_fleet?['vehicles'] ?? []))
            CheckboxListTile(
              title: Text(
                '${v['vehicle_label']} · ${v['payload_capacity_kg']} kg',
              ),
              subtitle: Text(
                vehicleHorizonWarning(v, _overview?['policy_id']) ??
                    (v['eligible_for_planning'] == true
                        ? 'Eligible for planning'
                        : _vehicleAvailability(v)),
              ),
              value: _selected.contains(v['vehicle_id']),
              onChanged: actionsEnabled && _vehicleAllowed(v)
                  ? (selected) => setState(() {
                      if (selected == true) {
                        _selected.add(v['vehicle_id'] as String);
                      } else {
                        _selected.remove(v['vehicle_id']);
                      }
                      _clearGenerated();
                      _planRequest = const Uuid().v4();
                    })
                  : null,
            ),
          const GeoSectionTitle('Eligible claimed pickup tasks'),
          if (fresh && !loading && _overview != null && _displayClaims.isEmpty)
            const ListTile(
              title: Text(
                'No pickups available for a new route. Check your existing routes below.',
              ),
            ),
          for (final t in _displayClaims)
            FutureBuilder(
              future: _pickupDescriptions,
              builder: (context, snapshot) => _eligiblePickupCard(
                t,
                fresh && snapshot.connectionState == ConnectionState.done
                    ? (snapshot.data ?? const {})[t['task_id']]
                    : null,
              ),
            ),
          ..._otherClaimedSection(),
          if (_overview != null && _overview!['policy_id'] == null)
            const Text(
              'Route planning is unavailable. Your claim is retained.',
              key: Key('routing-policy-unavailable'),
            ),
          if (_routeOperation.isNotEmpty && !_pendingAuthorization)
            GeoNoticeCard(
              tone: GeoTone.info,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Saved routing request',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  if (error == null)
                    Text(savedRoutingOperationMessage(_routeOperation)),
                  if (_routeOperation['status'] == 'authorized')
                    TextButton(
                      key: const Key('archive-authorization'),
                      onPressed: actionsEnabled ? _archiveAuthorization : null,
                      child: const Text('Keep history / allow new planning'),
                    )
                  else if (NgoRoutingRepository.isFinishedPreflight(
                    _routeOperation,
                  ))
                    TextButton(
                      onPressed: actionsEnabled ? _dismissFinishedSetup : null,
                      child: const Text('Dismiss interrupted setup'),
                    ),
                ],
              ),
            ),
          _planningNotices(),
          for (final guidance in _capacityGuidance) Text(guidance),
          FilledButton.icon(
            key: const Key('generate-route'),
            onPressed: !_generating && !_starting && _generationBlocker == null
                ? _generate
                : null,
            icon: _generating
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.route),
            label: Text(
              _generating
                  ? 'Generating route…'
                  : _generated == null
                  ? 'Generate Route'
                  : 'Generate a new route',
            ),
          ),
          if (_generated != null) ...[
            const GeoSectionTitle('Proposed route'),
            _generatedRouteCard(context),
          ],
          const SizedBox(height: 20),
          const GeoSectionTitle('Your pickup routes'),
          if (actionsEnabled &&
              _fleet != null &&
              error == null &&
              _routeOperation['status'] != 'authorization_unknown' &&
              (_overview?['routes'] as List?)?.isEmpty == true)
            const Text('No pickup routes yet.'),
          for (final r in routingRows(_overview?['routes'] ?? []))
            PickupRouteCard(
              overview: r,
              detail: _routeDetails[r['route_id']],
              fresh: actionsEnabled,
              onTap: () => _openRoute(r['route_id'] as String),
              reconciliationRequired: routeNeedsReconciliation(
                _routeDetails[r['route_id']],
                _claims,
              ),
              reconciliationVerified:
                  _claimsVerified && _routeDetails[r['route_id']] != null,
            ),
        ],
      ),
    ),
  );

  String _vehicleAvailability(Map<String, dynamic> vehicle) {
    final bound = _routeDetails.values.any(
      (r) =>
          r['vehicle_id'] == vehicle['vehicle_id'] &&
          r['authorization_confirmed'] == true,
    );
    if (vehicle['active_flag'] == false) return 'Inactive vehicle';
    if (bound) {
      return 'Reserved';
    }
    if (vehicle['available_for_planning'] == false) {
      return 'Not available for new planning. Review vehicle availability and depot verification.';
    }
    return 'Not eligible: reservation, depot verification or other backend checks require review.';
  }

  String? get _generationBlocker {
    if (_routeOperation.isNotEmpty) {
      if (_routeOperation['status'] == 'infeasible') {
        return 'No feasible route was found for your previous selection. '
            'In Route Support, check the outcome and finish the attempt before '
            'planning with different eligible pickups or vehicles.';
      }
      if (_routeOperation['status'] == 'rejected') {
        return 'In Route Support, confirm the rejection and finish the previous '
            'attempt before starting another.';
      }
      return 'Review the saved routing request before starting another.';
    }
    if (_notProcessedPlanning) {
      return 'The previous request was not completed. Use Try again to resend it.';
    }
    if (_pendingPlanning['status'] == 'rejected' &&
        _pendingPlanning['failure_code'] == 'SNAPSHOT_STALE' &&
        NgoRoutingRepository.needsPlanningReconciliation(_pendingPlanning)) {
      return 'The previous request expired. In Route Support, check its outcome and retire it before generating a new route.';
    }
    if (NgoRoutingRepository.needsPlanningReconciliation(_pendingPlanning)) {
      return 'A previous planning request is pending. Open Route Support to review it.';
    }
    if (!actionsEnabled) {
      return 'Wait for the route setup to finish loading or refresh to continue.';
    }
    if (_overview?['policy_id'] is! String) {
      return 'No routing policy is available.';
    }
    if (_overview?['authorization_enforced'] != true) {
      return 'Route authorization is unavailable.';
    }
    if (!repository.planningConfigured) {
      return 'The route planner is not configured. Check Route Support.';
    }
    if (_displayClaims.isEmpty) {
      return 'Generate Route is unavailable because no claimed pickup is '
          'currently eligible for route planning.';
    }
    if (_selected.isEmpty) return 'Select an eligible vehicle to continue.';
    if (_selected.length > 1) {
      return 'Select one vehicle. Start Route runs one vehicle route at a time.';
    }
    return null;
  }

  /// Display only; never selectable and never sent to route planning.
  List<ClaimCard> get _otherClaims => otherClaimedPickups(
    overview: _overview,
    claims: _claims,
    routeDetails: _routeDetails.values,
  );

  List<Widget> _otherClaimedSection() {
    // Without the protected overview, eligible and other pickups cannot be told
    // apart, so nothing is listed (claim cards never imply eligibility).
    if (_overview == null) return const [];
    if (!_claimsVerified) {
      return const [
        GeoSectionTitle('Not currently plannable'),
        ListTile(
          key: Key('other-claims-unavailable'),
          title: Text('Unable to load other claimed pickups.'),
        ),
      ];
    }
    final others = _otherClaims;
    if (others.isEmpty) return const [];
    return [
      const GeoSectionTitle('Not currently plannable'),
      for (final card in others)
        Card(
          key: ValueKey('other-claim-${card.claimId}'),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: DonationCardContent(
              title: card.title ?? 'Claimed pickup',
              titleStyle: geoTitleStyle(context),
              badge: GeoStatusChip(card.badge),
              facts: {
                ...pickupReferenceFacts(card.raw),
                if (card.listingWeightKg case final weight?)
                  'Weight': '$weight kg',
                'Pickup type': otherClaimedPickupType(card),
                if (card.taskStatus case final status?)
                  'Pickup status': status == 'CONFIRMED' ? 'Confirmed' : status,
                'Lease expires': routeMytTime(card.raw['lease_expires_at']),
                'Pickup hours': otherClaimedPickupHours(
                  card,
                  _overview?['pickup_time_rule'],
                ),
              },
            ),
          ),
        ),
    ];
  }

  Iterable<String> get _capacityGuidance sync* {
    final vehicles = routingRows(_fleet?['vehicles'] ?? [])
        .where(
          (vehicle) =>
              _selected.contains(vehicle['vehicle_id']) &&
              _vehicleAllowed(vehicle),
        )
        .toList();
    if (vehicles.isEmpty) return;
    final capacities = vehicles
        .map((vehicle) => num.tryParse('${vehicle['payload_capacity_kg']}'))
        .toList();
    if (capacities.any(
      (value) => value == null || !value.isFinite || value <= 0,
    )) {
      return;
    }
    final largest = capacities.whereType<num>().reduce((a, b) => a > b ? a : b);
    for (final pickup in _displayClaims) {
      final weight = num.tryParse(
        '${pickup['load_kg'] ?? pickup['listing_weight_kg']}',
      );
      if (weight != null && weight.isFinite && weight > largest) {
        yield '${pickup['title'] ?? 'This pickup'} weighs $weight kg, but the '
            'largest selected vehicle can carry only $largest kg. '
            'A pickup cannot be split across vehicles.';
      }
    }
  }

  Widget _eligiblePickupCard(
    Map<String, dynamic> task,
    Map<String, dynamic>? detail,
  ) {
    final pickup = {
      ...task,
      ...?detail,
      'title': detail?['title'] ?? task['title'],
    };
    final claim = ClaimCard.fromJson(task);
    final photoUrl = repository.pickupPhotoUrl;
    final path = claim.primaryImagePath;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: DonationCardContent(
          title: pickupTitle(pickup),
          titleStyle: geoTitleStyle(context),
          badge: PickupTypeBadge(
            sourceType: task['source_type'],
            fallback: const GeoStatusChip('Unavailable'),
          ),
          thumbnail:
              fresh &&
                  claim.isValidActive &&
                  photoUrl != null &&
                  path != null &&
                  path.isNotEmpty
              ? PickupThumbnail(path: path, resolve: photoUrl)
              : null,
          facts: {
            ...pickupReferenceFacts(pickup),
            'Weight':
                '${routeLoadText(task['load_kg'] ?? task['listing_weight_kg'])} kg',
            if (claim.isValidActive) 'Claim status': claim.badge,
            if (task['task_status'] == 'CONFIRMED') 'Task status': 'Confirmed',
          },
          footer: Text(
            claimLeaseMessage(task, eligible: true, showEligibility: false),
          ),
        ),
      ),
    );
  }

  List<Map<String, dynamic>> get _displayClaims {
    // The protected overview is the only admission authority. Claim cards enrich
    // those admitted tasks; they never add an excluded task back into routing.
    final cards = {for (final c in _claims) c['claim_id']: c};
    return routingRows(_overview?['eligible_tasks'] ?? [])
        .where((task) {
          final card = cards[task['claim_id']];
          if (card == null) return true;
          if (card['lease_is_expired'] == true ||
              card['lease_recovery_pending'] == true) {
            return false;
          }
          final now = DateTime.tryParse('${card['server_now'] ?? ''}');
          final end = DateTime.tryParse('${card['lease_expires_at'] ?? ''}');
          return now == null || end == null || end.isAfter(now);
        })
        .map(
          (task) => {
            ...?cards[task['claim_id']],
            ...task,
            'title': task['title'] ?? cards[task['claim_id']]?['title'],
          },
        )
        .toList();
  }
}

class NgoRouteDetailPage extends StatefulWidget {
  const NgoRouteDetailPage({
    super.key,
    required this.routeId,
    this.repository,
    this.mapBuilder,
    this.coordinationRepository,
    this.contactLoader,
    this.dialer,
    this.routeGeometryLoader,
    this.geometryMapBuilder,
  });
  final String routeId;
  final RoutingMapBuilder? mapBuilder;

  /// Verified road geometry read. Defaults to none (markers only); the
  /// routes page passes the owner-scoped `get_my_route_geometry` RPC.
  final Future<RouteGeometry> Function(String route)? routeGeometryLoader;
  final RoutingGeometryMapBuilder? geometryMapBuilder;
  final NgoRoutingRepository? repository;

  /// Current pickup contact read. Defaults to the owner-scoped
  /// `get_my_current_pickup_contact` RPC when the page reads live; injected by
  /// tests.
  final Future<PickupContact> Function(String route, String task)?
  contactLoader;

  /// Opens the dialer for the contact's Call action (tests inject a fake).
  final PickupDialer? dialer;

  /// Reconciliation reads/submissions for "View Reconciliation". Defaults to
  /// the live participant-scoped repository; injected only by tests.
  final ClaimCoordinationRepository? coordinationRepository;
  @override
  State<NgoRouteDetailPage> createState() => _NgoRouteDetailPageState();
}

class _NgoRouteDetailPageState extends NgoSessionPage<NgoRouteDetailPage> {
  @override
  NgoRoutingRepository? get injectedRepository => widget.repository;
  Map<String, dynamic>? _route;
  Map<String, dynamic> _execution = {};
  String? _pendingMixedCloseRequest;
  List<Map<String, dynamic>> _resolutionClaims = [];
  bool _resolutionClaimsVerified = false;
  Future<Map<String, Map<String, dynamic>>>? _stopDescriptions;
  Timer? _privateLocationExpiry;

  /// Incremented by every successful route read: geometry is re-read then.
  int _geometryEpoch = 0;

  /// Contact of the current pickup (memory only), and the stop it belongs to.
  /// Cleared whenever the route read is refreshed, invalidated or redacted.
  Future<PickupContact>? _contact;
  String? _contactTaskId;
  Timer? _contactExpiry;
  static const _leaseSafetyMargin = Duration(seconds: 2);
  late final _executor = RouteExecutionController(repository);
  late final _checkpointRepository = ClaimCoordinationRepository(
    rpc: (name, params) => repository.coordinationRpc(name, params),
    identity: () => repository.identity,
  );
  Future<PickupContact> Function(String, String)? get _contactLoader =>
      widget.contactLoader ??
      (widget.repository == null ? repository.currentPickupContact : null);

  void _clearContact() {
    _contactExpiry?.cancel();
    _contactExpiry = null;
    _contact = null;
    _contactTaskId = null;
  }

  @override
  void invalidate() {
    _clearContact();
    super.invalidate();
  }

  @override
  Future<Object?> fetch() async {
    // Never show a contact from an earlier read while this one is pending or
    // if it fails.
    _clearContact();
    final pendingClose = await repository.pendingMixedRouteClosure(
      widget.routeId,
    );
    final route = await repository.detail(widget.routeId);
    List<Map<String, dynamic>> claims = [];
    bool claimsVerified = false;
    // Account for the time spent fetching claims and reconciling the route.
    final claimReadAge = Stopwatch()..start();
    try {
      claims = await repository.claimedPickups();
      claimsVerified = true;
    } catch (_) {
      // Missing evidence is never permission to release or start a pickup.
    }
    final execution = await _executor.reconcile(widget.routeId, route);
    return {
      'route': route,
      'resolution_claims': claims,
      'resolution_claims_verified': claimsVerified,
      'execution': execution,
      'claim_read_age': claimReadAge.elapsed,
      'pending_mixed_close_request': pendingClose,
    };
  }

  @override
  void received(Object? value) {
    final data = routingObject(value);
    _geometryEpoch++;
    final route = routingObject(data['route']);
    _execution = routingObject(data['execution']);
    _pendingMixedCloseRequest = data['pending_mixed_close_request'] as String?;
    _resolutionClaims = routingRows(data['resolution_claims'] ?? []);
    _resolutionClaimsVerified = data['resolution_claims_verified'] == true;
    final claimsById = {
      for (final row in _resolutionClaims)
        if (row['claim_id'] is String)
          row['claim_id'] as String: ClaimCard.fromJson(row),
    };
    _privateLocationExpiry?.cancel();
    _privateLocationExpiry = null;
    Duration? nextExpiryDelay;
    final stops = <Map<String, dynamic>>[];
    for (final rawStop in routingRows(route['stops'])) {
      final stop = Map<String, dynamic>.from(rawStop);
      if (stop['source_type'] == 'DIRECT_DONATION') {
        final claim = claimsById[stop['claim_id']?.toString()];
        if (claim?.isValidActive != true) {
          _redactPrivateStopLocation(stop);
        } else {
          final expiresAt = claim!.leaseExpiresAt!;
          final serverNow = claim.serverNow!;
          final delay = expiresAt.difference(serverNow);
          if (nextExpiryDelay == null || delay < nextExpiryDelay) {
            nextExpiryDelay = delay;
          }
        }
      }
      stops.add(stop);
    }
    if (nextExpiryDelay != null) {
      if (nextExpiryDelay <= _leaseSafetyMargin) {
        // If the valid response is already near lease expiry, hide direct
        // locations now and refresh after its server-derived remaining time.
        for (final stop in stops) {
          if (stop['source_type'] == 'DIRECT_DONATION') {
            _redactPrivateStopLocation(stop);
          }
        }
        final delay = nextExpiryDelay > Duration.zero
            ? nextExpiryDelay
            : Duration.zero;
        _privateLocationExpiry = Timer(delay, () => unawaited(reload()));
      } else {
        _privateLocationExpiry = Timer(
          nextExpiryDelay - _leaseSafetyMargin,
          _expirePrivateLocations,
        );
      }
    }
    _route = {...route, 'stops': stops};
    final current = _currentStop;
    _stopDescriptions =
        _resolutionClaimsVerified &&
            route['authorization_confirmed'] == true &&
            const {'AUTHORISED', 'IN_PROGRESS'}.contains(route['route_status'])
        ? repository.pickupDescriptions(
            stops
                .where(
                  (stop) =>
                      (stop['source_type'] == 'DIRECT_DONATION' &&
                          stop['donation_id'] == null) ||
                      (stop['source_type'] == 'HUB_BATCH' &&
                          stop['task_id'] == current?['task_id'] &&
                          routeDisplayAddress(stop['pickup_address']) ==
                              'Address unavailable'),
                )
                .toList(),
            _resolutionClaims,
          )
        : null;
    // Contact only for the current, authorized, dispatched pickup.
    final contactStop = pickupContactStop(_route);
    final contactClaim = claimsById[contactStop?['claim_id']?.toString()];
    final remaining = contactClaim?.canComplete == true
        ? contactClaim!.leaseExpiresAt!.difference(contactClaim.serverNow!) -
              (data['claim_read_age'] as Duration)
        : Duration.zero;
    final loader = _contactLoader;
    if (contactStop == null ||
        loader == null ||
        remaining <= _leaseSafetyMargin) {
      _clearContact();
    } else {
      final task = contactStop['task_id'] as String;
      _contactTaskId = task;
      _contact = loader(widget.routeId, task)..ignore();
      // Hub contacts also need a lease deadline, independent of the route's
      // freshness timer and the direct pickup location timer.
      _contactExpiry = Timer(remaining - _leaseSafetyMargin, () {
        if (mounted) setState(_clearContact);
      });
    }
  }

  static void _redactPrivateStopLocation(Map<String, dynamic> stop) {
    stop['pickup_address'] = null;
    stop['pickup_latitude'] = null;
    stop['pickup_longitude'] = null;
    stop['pickup_road_node_id'] = null;
    stop['can_start'] = false;
    stop['can_complete'] = false;
  }

  void _expirePrivateLocations() {
    if (!mounted || _route == null) return;
    setState(() {
      _clearContact();
      _route = {
        ..._route!,
        'stops': [
          for (final raw in routingRows(_route!['stops']))
            if (raw['source_type'] == 'DIRECT_DONATION')
              _redactedCopy(raw)
            else
              raw,
        ],
      };
    });
    _privateLocationExpiry = Timer(
      const Duration(seconds: 2),
      () => unawaited(reload()),
    );
  }

  static Map<String, dynamic> _redactedCopy(Map<String, dynamic> stop) {
    final result = Map<String, dynamic>.from(stop);
    _redactPrivateStopLocation(result);
    return result;
  }

  @override
  void clearSessionData() {
    _privateLocationExpiry?.cancel();
    _privateLocationExpiry = null;
    _clearContact();
    _route = null;
    _execution = {};
    _pendingMixedCloseRequest = null;
    _resolutionClaims = [];
    _resolutionClaimsVerified = false;
    _stopDescriptions = null;
  }

  @override
  void dispose() {
    _privateLocationExpiry?.cancel();
    _clearContact();
    super.dispose();
  }

  bool get authorized =>
      actionsEnabled &&
      _route?['authorization_confirmed'] == true &&
      !RouteExecutionController.held(_execution);

  bool get _isTerminal => const {
    'COMPLETED',
    'CANCELLED',
    'ABANDONED',
  }.contains(_route?['route_status']);

  bool get canRecoverSavedDeferral =>
      actionsEnabled && _route?['authorization_confirmed'] == true;

  Map<String, dynamic>? get _currentStop =>
      _route == null ? null : RouteExecutionController.currentStop(_route!);

  /// The NGO's own claim cards for this route's stops (display evidence only).
  Map<String, ClaimCard> get _claimCardsById => {
    for (final row in _resolutionClaims)
      if (row['claim_id'] is String)
        row['claim_id'] as String: ClaimCard.fromJson(row),
  };

  /// The backend's next executable stop, only while an unresolved earlier
  /// pickup blocks dispatch. Never derived locally.
  String? get _blockedNextTaskId =>
      _route?['dispatch_block_reason'] == 'PREVIOUS_PICKUP_UNRESOLVED'
      ? (_route?['next_executable_task_id'] as String?)
      : null;

  Future<void> _openStopReconciliation(Map<String, dynamic> stop) async {
    final claim = stop['claim_id'];
    if (claim is! String) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => ClaimReconciliationPage(
          claimId: claim,
          title: 'Stop ${stop['stop_order']} reconciliation',
          viewerRole: 'NGO',
          sourceType: stop['source_type'] as String?,
          routeNotice: stop['task_status'] == 'DISPATCHED'
              ? 'While this pickup is unresolved, the next pickup on this route stays blocked.'
              : null,
          repository: widget.coordinationRepository,
        ),
      ),
    );
    // Reconciliation may have changed the route: re-read authoritative detail.
    if (mounted) await reload();
  }

  /// In-card notice for a stop whose backend state needs attention, or null.
  Widget? _stopNotice(
    Map<String, dynamic> stop, {
    required bool hasReconciliation,
    required bool leaseExpired,
    required Widget? feasibilityWarning,
  }) {
    if (hasReconciliation) {
      return GeoNoticeCard(
        key: Key('stop-reconciliation-${stop['task_id']}'),
        tone: GeoTone.warning,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(stopReconciliationMessage(stop, leaseExpired: leaseExpired)),
            if (stop['can_defer'] == true)
              const Text('If you skip this pickup, it stays assigned to you.'),
            ?feasibilityWarning,
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: Key('view-reconciliation-${stop['task_id']}'),
              onPressed: stop['claim_id'] is String && !busy
                  ? () => _openStopReconciliation(stop)
                  : null,
              icon: const Icon(Icons.fact_check_outlined),
              label: const Text('View Reconciliation'),
            ),
          ],
        ),
      );
    }
    if (stop['lease_expired_pending_recovery'] == true) {
      return GeoNoticeCard(
        key: Key('stop-expiry-pending-${stop['task_id']}'),
        tone: GeoTone.warning,
        child: Text(
          stop['task_status'] == 'DISPATCHED'
              ? 'The claim expired during pickup. Resolve the handover before continuing this route. Refresh to check when reconciliation opens.'
              : 'The claim expired. Refresh to check when reconciliation opens.',
        ),
      );
    }
    return null;
  }

  bool get _canContinue =>
      mounted &&
      fresh &&
      ModalRoute.of(context)?.isCurrent == true &&
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);

  Future<void> _action(Future<void> Function() action) async {
    final previousAttempt = (_execution['attempt'] as Map?)?['id'];
    await perform(action);
    final failure = error;
    if (mounted) {
      await reload();
      final attempt = _execution['attempt'] as Map?;
      final reconciled =
          attempt?['id'] != previousAttempt &&
          attempt?['outcome'] == 'observed_confirmed';
      if (mounted && failure != null && !reconciled) {
        setState(() => error = failure);
      }
    }
  }

  @override
  Widget build(BuildContext context) =>
      GeoRoleTheme(child: _buildRolePage(context));

  Widget _routeSummary(BuildContext context) {
    final route = _route;
    final status = route?['route_status'];
    return Card(
      key: const Key('route-summary'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _RouteDetailHeading(
              title: '${route?['vehicle_label'] ?? 'Assigned vehicle'}',
              status: routeStatusLabel(status),
              tone: switch (status) {
                'AUTHORISED' || 'IN_PROGRESS' => GeoTone.info,
                'COMPLETED' => GeoTone.success,
                _ => GeoTone.neutral,
              },
            ),
            const SizedBox(height: 12),
            _RouteDetailFacts({
              'Pickups': '${route?['pickup_count'] ?? '—'}',
              'Total weight': '${routeLoadText(route?['total_load_kg'])} kg',
              'Distance': '${routeNumber(route?['total_distance_km'])} km',
              'Estimated duration':
                  '${routeNumber(route?['total_duration_min'])} min',
              'Planned departure': routeMytTime(route?['departure_at']),
              'Actual pickup start': routeMytTime(
                route?['actual_started_at'],
                missing: route == null ? 'Unavailable' : 'Not started',
              ),
            }),
            const SizedBox(height: 8),
            Text(
              'Estimated duration includes service, waiting and return to depot.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (_isTerminal || route?['authorization_confirmed'] != true) ...[
              const Divider(height: 20),
              Text(switch (status) {
                'COMPLETED' => 'Route completed. No further pickup actions.',
                'CANCELLED' => 'Route cancelled. No further pickup actions.',
                'ABANDONED' =>
                  'Route closed. Review the individual pickup outcomes below.',
                _ => 'No current database authorization — actions disabled',
              }, key: const Key('route-authority')),
            ],
          ],
        ),
      ),
    );
  }

  Widget _dispatchNotice(Object reason) {
    final previousPickup = reason == 'PREVIOUS_PICKUP_UNRESOLVED';
    return GeoNoticeCard(
      key: const Key('dispatch-block-reason'),
      tone: previousPickup ? GeoTone.info : GeoTone.warning,
      child: Text(routingDispatchMessage(reason)),
    );
  }

  Map<String, dynamic> _stopIdentity(
    Map<String, dynamic> stop, [
    Map<String, dynamic>? description,
  ]) {
    final claim = _claimCardsById[stop['claim_id']];
    return {
      ...?claim?.raw,
      ...stop,
      ...?description,
      'title': stop['title'] ?? description?['title'] ?? claim?.title,
    };
  }

  Widget _stopDetails(
    Map<String, dynamic> stop,
    Map<String, dynamic>? description,
  ) {
    final claim = _claimCardsById[stop['claim_id']];
    final pickup = _stopIdentity(stop, description);
    final released = stop['deferred_status'] == 'RESOLVED_UNCOLLECTED';
    final hasReconciliation = stopHasOpenReconciliation(stop);
    final leaseExpired =
        stop['lease_expired_pending_recovery'] == true ||
        claim?.leaseIsExpired == true;
    final feasibilityWarning =
        !released &&
            stop['projected_feasible'] == false &&
            !(leaseExpired &&
                hasReconciliation &&
                stop['projection_reason'] == 'LEASE')
        ? Text(
            stopInfeasibleMessage(
              stop['projection_reason'],
              started:
                  stop['task_status'] == 'DISPATCHED' ||
                  stop['actual_started_at'] != null,
              canRemove: stop['can_detach'] == true,
              canComplete: _canCompleteStop(stop),
            ),
            key: Key('stop-infeasible-${stop['task_id']}'),
          )
        : null;
    final showProjection =
        !released &&
        stop['detached'] != true &&
        stop['projected_completion'] != null &&
        stop['task_status'] != 'COLLECTED';
    // Labels only: the stored planned and projected timestamps are unchanged.
    final timing = stopTimingLabel(stop, routingRows(_route?['stops'] ?? []));
    final current = _currentStop;
    final isCurrent =
        !_isTerminal &&
        current != null &&
        stop['task_id'] == current['task_id'];
    var address = routeDisplayAddress(stop['pickup_address']);
    if (isCurrent &&
        fresh &&
        (address.isEmpty || address == 'Address unavailable') &&
        (stop['source_type'] == 'HUB_BATCH' ||
            (stop['source_type'] == 'DIRECT_DONATION' &&
                stop['pickup_latitude'] != null))) {
      // The owned claim detail can supply display text. A redacted household
      // location stays redacted, including after the lease timer fires.
      address = routeDisplayAddress(description?['pickup_address']);
    }
    final currentNeedsAttention =
        current != null &&
        (stopHasOpenReconciliation(current) ||
            current['lease_expired_pending_recovery'] == true);
    final status = routeStopLabel(
      stop,
      routeStatus: _route?['route_status'] as String?,
      currentTaskId: current?['task_id'] as String?,
      claimStatus: claim?.claimStatus,
      leaseIsExpired: claim?.leaseIsExpired,
      blockedNextTaskId: currentNeedsAttention ? _blockedNextTaskId : null,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _RouteDetailHeading(
          title: '${stop['stop_order']}. ${pickupTitle(pickup)}',
          status: status,
          tone: status == GeoLockStatusText.reconciliationRequired
              ? GeoTone.warning
              : null,
        ),
        const SizedBox(height: 12),
        _RouteDetailFacts(
          {
            ...pickupReferenceFacts(pickup),
            'Pickup type': pickupType(stop['source_type']),
            'Weight': '${routeLoadText(stop['load_kg'])} kg',
            timing.label: routeMytTime(stop['planned_arrival']),
            if (showProjection)
              expectedPickupDoneLabel: routeMytTime(
                stop['projected_completion'],
              ),
            if (showProjection)
              'Claim deadline': routeMytTime(stop['lease_deadline']),
          },
          key: showProjection
              ? Key('stop-projection-${stop['task_id']}')
              : null,
        ),
        if (timing.sameLocationNote case final note?) ...[
          const SizedBox(height: 4),
          Text(
            note,
            key: Key('stop-same-location-${stop['task_id']}'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
        if (isCurrent) ...[
          const SizedBox(height: 8),
          Text(address.isEmpty ? 'Address unavailable' : address),
        ],
        if (_contact != null &&
            fresh &&
            stop['task_id'] == _contactTaskId &&
            stop['task_id'] == current?['task_id']) ...[
          const SizedBox(height: 8),
          FutureBuilder<PickupContact>(
            key: ValueKey('pickup-contact-${stop['task_id']}'),
            future: _contact,
            builder: (context, snapshot) => PickupContactPanel(
              sourceType: stop['source_type'] as String?,
              contact: snapshot,
              dialer: widget.dialer ?? openPickupDialer,
            ),
          ),
        ],
        const SizedBox(height: 8),
        ?_stopNotice(
          stop,
          hasReconciliation: hasReconciliation,
          leaseExpired: leaseExpired,
          feasibilityWarning: feasibilityWarning,
        ),
        if (stop['detached'] == true)
          const Text(
            'This pickup was removed from the route. Its claim is still active and can be planned again.',
          ),
        if (!hasReconciliation && feasibilityWarning != null)
          GeoNoticeCard(tone: GeoTone.warning, child: feasibilityWarning),
        if (released)
          const Text(
            'This pickup was finalized by the backend. No action is needed.',
          ),
      ],
    );
  }

  bool _canCompleteStop(Map<String, dynamic> stop) =>
      authorized &&
      stop['can_complete'] == true &&
      stop['task_id'] == _currentStop?['task_id'];

  Widget _pickupActions(BuildContext context, Map<String, dynamic> stop) {
    final canComplete = _canCompleteStop(stop);
    final complete = FilledButton(
      style: canComplete
          ? FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            )
          : null,
      onPressed: canComplete
          ? () async {
              if (await routingConfirm(
                context,
                'Confirm handover?',
                'Confirm that the physical pickup and handover have completed.',
              )) {
                if (mounted) {
                  await _action(
                    () => _executor.completeCurrent(
                      widget.routeId,
                      stop['task_id'] as String,
                      canContinue: () => _canContinue,
                    ),
                  );
                }
              }
            }
          : null,
      child: const Text('Complete pickup', textAlign: TextAlign.center),
    );
    if (!canComplete) return complete;
    final noHandover = OutlinedButton(
      key: Key('report-unsuccessful-${stop['task_id']}'),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      ),
      onPressed: () async {
        final reason = await showUnsuccessfulPickupSheet(
          context,
          hub: stop['source_type'] == 'HUB_BATCH',
        );
        if (reason == null || !mounted) return;
        await _action(() async {
          await repository.reportUnsuccessfulPickup(
            widget.routeId,
            stop['task_id'] as String,
            reason,
          );
        });
        if (!context.mounted || !mounted || error != null) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Reported. Waiting for the donor or hub to confirm. Nothing has been released.',
            ),
          ),
        );
      },
      child: const Text('No handover', textAlign: TextAlign.center),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 260 &&
            MediaQuery.textScalerOf(context).scale(14) > 22) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [complete, noHandover],
          );
        }
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: complete),
              const SizedBox(width: 8),
              Expanded(child: noHandover),
            ],
          ),
        );
      },
    );
  }

  bool get _currentHandoverNeedsReview {
    final stop = _currentStop;
    return stop != null &&
        stop['task_status'] == 'DISPATCHED' &&
        (stopHasOpenReconciliation(stop) ||
            stop['lease_expired_pending_recovery'] == true);
  }

  String? get _executionMessage {
    final message = _execution['message'];
    if (message is! String ||
        message ==
            'Route started. Complete the current pickup after collection.') {
      return null;
    }
    if (_currentHandoverNeedsReview &&
        _execution['status'] == 'paused' &&
        _route?['dispatch_block_reason'] == 'PREVIOUS_PICKUP_UNRESOLVED' &&
        (message.endsWith(
              routingDispatchMessage('PREVIOUS_PICKUP_UNRESOLVED'),
            ) ||
            message.endsWith(
              'the next pickup stays blocked until it is resolved.',
            ))) {
      return null;
    }
    return message;
  }

  Widget _buildRolePage(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Route details'),
      actions: [
        IconButton(
          onPressed: busy ? null : reload,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: RefreshIndicator(
      onRefresh: reload,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          ...notices,
          if (!_resolutionClaimsVerified && !loading)
            const Text('Reconciliation status unavailable; refresh to verify.'),
          _routeSummary(context),
          if (_executionMessage case final String message)
            ListTile(
              key: const Key('route-execution-message'),
              leading: Icon(
                RouteExecutionController.held(_execution)
                    ? Icons.warning_amber
                    : Icons.route,
              ),
              title: Text(message),
            ),
          if (_route != null &&
              _currentStop != null &&
              !_isTerminal &&
              _currentStop?['task_status'] != 'DISPATCHED')
            FilledButton(
              key: const Key('start-route'),
              onPressed: authorized && _currentStop?['can_start'] == true
                  ? () => _action(
                      () => _executor.startRoute(
                        widget.routeId,
                        canContinue: () => _canContinue,
                      ),
                    )
                  : null,
              child: Text(
                _route?['actual_started_at'] == null &&
                        _execution['intent_id'] == null
                    ? 'Start Route'
                    : 'Continue route',
              ),
            ),
          if (const {
                'AUTHORISED',
                'IN_PROGRESS',
              }.contains(_route?['route_status']) &&
              _route?['depot'] is Map) ...[
            ProposedRouteMap(
              key: ValueKey('authorized-map-${widget.routeId}'),
              mapBuilder: widget.mapBuilder,
              geometryMapBuilder: widget.geometryMapBuilder,
              geometryLoader: widget.routeGeometryLoader == null
                  ? null
                  : () => widget.routeGeometryLoader!(widget.routeId),
              // Re-read (and clear) the road path whenever a stop changes.
              geometryKey: [
                repository.identity,
                _geometryEpoch,
                _route!['route_status'],
                _route!['actual_started_at'],
                for (final stop in routingRows(_route!['stops']))
                  '${stop['task_id']}:${stop['task_status']}:'
                      '${stop['deferred_status']}:${stop['actual_started_at']}:'
                      '${stop['pickup_latitude'] != null}',
              ].join('|'),
              route: {
                'depot': _route!['depot'],
                'stops': [
                  for (final stop in routingRows(_route!['stops']))
                    {
                      ...stop,
                      'latitude': stop['pickup_latitude'],
                      'longitude': stop['pickup_longitude'],
                      'display_name': pickupTitle(_stopIdentity(stop)),
                      // HB-/DN- reference for the shared-location stop list,
                      // from the NGO's own claim (same as the stop cards).
                      'pickup_reference': pickupReference(_stopIdentity(stop)),
                      'pickup_reference_label': pickupReferenceLabel(
                        _stopIdentity(stop)['source_type'],
                      ),
                      'display_address': routeDisplayAddress(
                        stop['pickup_address'],
                      ),
                    },
                ],
              },
            ),
          ],
          if (_route?['dispatch_block_reason'] case final Object reason
              when reason != 'PREVIOUS_PICKUP_UNRESOLVED' ||
                  !_currentHandoverNeedsReview)
            _dispatchNotice(reason),
          if (_route?['awaiting_individual_reconciliation'] == true)
            const ListTile(
              key: Key('awaiting-individual-reconciliation'),
              leading: Icon(Icons.hourglass_top),
              title: Text('Awaiting individual reconciliation'),
              subtitle: Text(
                'Other eligible pickups are complete. The skipped pickup remains assigned and the vehicle stays reserved until it has a final outcome.',
              ),
            ),
          if (_execution['status'] == 'retryable_same_request' &&
              (_execution['attempt'] as Map?)?['kind'] == 'defer')
            Card(
              key: const Key('retry-saved-deferral'),
              child: ListTile(
                leading: const Icon(Icons.sync),
                title: const Text('Skip request outcome is uncertain'),
                subtitle: const Text(
                  'Check the protected receipt and, only if absent, retry the same saved request ID.',
                ),
                trailing: OutlinedButton(
                  onPressed: canRecoverSavedDeferral
                      ? () async {
                          final attempt = _execution['attempt'] as Map;
                          await _action(
                            () => _executor.deferForReconciliation(
                              widget.routeId,
                              attempt['task_id'] as String,
                              canContinue: () => _canContinue,
                            ),
                          );
                        }
                      : null,
                  child: const Text('Recover saved request'),
                ),
              ),
            ),
          if (_pendingMixedCloseRequest != null)
            Card(
              key: const Key('recover-mixed-route-close'),
              child: ListTile(
                leading: const Icon(Icons.receipt_long),
                title: const Text('Mixed route closure needs receipt recovery'),
                subtitle: const Text(
                  'Check the protected receipt. If the original closure did not commit, the same saved request ID will be used.',
                ),
                trailing: OutlinedButton(
                  onPressed: actionsEnabled
                      ? () => _action(() => repository.close(widget.routeId))
                      : null,
                  child: const Text('Recover saved closure'),
                ),
              ),
            ),
          for (final s in routingRows(_route?['stops'] ?? []))
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FutureBuilder(
                      future: _stopDescriptions,
                      builder: (context, snapshot) => _stopDetails(
                        s,
                        fresh &&
                                snapshot.connectionState == ConnectionState.done
                            ? (snapshot.data ?? const {})[s['task_id']]
                            : null,
                      ),
                    ),
                    if (!_isTerminal &&
                        s['detached'] != true &&
                        s['deferred_status'] != 'RESOLVED_UNCOLLECTED') ...[
                      _pickupActions(context, s),
                      if (s['can_detach'] == true || s['can_defer'] == true)
                        Wrap(
                          spacing: 8,
                          children: [
                            if (s['can_detach'] == true)
                              OutlinedButton(
                                key: Key('detach-stop-${s['task_id']}'),
                                onPressed: authorized
                                    ? () async {
                                        if (await routingConfirm(
                                          context,
                                          'Remove this pickup from the route?',
                                          'This pickup can no longer be collected before its claim deadline. '
                                              'It will be removed from this route without being collected. '
                                              'Your claim stays active and can be planned again. '
                                              'Other pickups are not affected.',
                                        )) {
                                          if (mounted) {
                                            await _action(
                                              () => _executor.detachStop(
                                                widget.routeId,
                                                s['task_id'] as String,
                                              ),
                                            );
                                          }
                                        }
                                      }
                                    : null,
                                child: const Text('Remove from route'),
                              ),
                            if (s['can_defer'] == true)
                              OutlinedButton(
                                key: Key('defer-pickup-${s['task_id']}'),
                                onPressed: authorized
                                    ? () async {
                                        if (await routingConfirm(
                                          context,
                                          'Skip this pickup for now?',
                                          'This stop will remain assigned and require individual reconciliation. It will not be collected, released, or reassigned. You can continue only if the backend confirms the remaining route is safe.',
                                        )) {
                                          if (mounted) {
                                            await _action(
                                              () => _executor
                                                  .deferForReconciliation(
                                                    widget.routeId,
                                                    s['task_id'] as String,
                                                    canContinue: () =>
                                                        _canContinue,
                                                  ),
                                            );
                                          }
                                        }
                                      }
                                    : null,
                                child: const Text('Skip for now and continue'),
                              ),
                          ],
                        ),
                    ],
                  ],
                ),
              ),
            ),
          if (!_isTerminal &&
              _route != null &&
              _route?['actual_started_at'] != null)
            VehicleDepotCheckpoint(
              key: ValueKey('checkpoint-${widget.routeId}'),
              routeId: widget.routeId,
              requiredCheckpoint:
                  _route?['vehicle_checkpoint_required'] == true &&
                  _route?['can_close'] != true,
              authorized: authorized,
              repository: _checkpointRepository,
              readRoute: () => repository.detail(widget.routeId),
              onChanged: reload,
            ),
          if (routeNoCollectionSummary(_route) != null)
            Text(routeNoCollectionSummary(_route)!),
          if (!_isTerminal && routeNoCollectionSummary(_route) == null) ...[
            if (_route?['can_close'] == false &&
                _route?['vehicle_checkpoint_required'] != true)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  'Complete or resolve all pickups before closing this route.',
                ),
              ),
            FilledButton(
              onPressed: authorized && _route?['can_close'] == true
                  ? () async {
                      if (await routingConfirm(
                        context,
                        'Close route and release vehicle?',
                        _route?['closure_kind'] == 'NO_COLLECTION'
                            ? 'No goods were collected. Confirm the vehicle is back at its registered NGO depot and under NGO control. This closes the started route without claiming goods were returned.'
                            : _route?['closure_outcome'] == 'ABANDONED'
                            ? 'Confirm every pickup has a final outcome and the vehicle has returned to its NGO depot. The route will close as ABANDONED because at least one pickup was independently resolved as uncollected.'
                            : 'Confirm that all pickups are complete and the vehicle has returned to its NGO depot.',
                      )) {
                        if (mounted) {
                          await _action(() => repository.close(widget.routeId));
                        }
                      }
                    }
                  : null,
              child: Text(
                _route?['closure_kind'] == 'NO_COLLECTION'
                    ? 'Confirm Return & Close Route'
                    : 'Confirm depot return and close route',
              ),
            ),
          ],
          // Cancel is offered only for a route the backend still reports as
          // AUTHORISED (never started) AND cancellable. Option C starts the
          // first stop atomically, so a normal IN_PROGRESS route never shows it.
          if (!_isTerminal &&
              _route?['route_status'] == 'AUTHORISED' &&
              _route?['can_cancel'] == true)
            TextButton(
              onPressed: authorized && _route?['can_cancel'] == true
                  ? () async {
                      if (await routingConfirm(
                        context,
                        'Cancel unstarted route?',
                        _route?['no_collection_cancellation_eligible'] == true
                            ? 'Cancel this route without collection. Released claims, pickup outcomes and route history will be preserved. The vehicle reservation will be released.'
                            : 'Pickup must not have started. PostgreSQL will check that every task can safely return to planning.',
                      )) {
                        if (mounted) {
                          await _action(
                            () => repository.cancel(widget.routeId),
                          );
                        }
                      }
                    }
                  : null,
              child: Text(
                _route?['no_collection_cancellation_eligible'] == true
                    ? 'Cancel Route — No Pickups Completed'
                    : 'Cancel unstarted route',
              ),
            ),
        ],
      ),
    ),
  );
}

class _RouteDetailHeading extends StatelessWidget {
  const _RouteDetailHeading({
    required this.title,
    required this.status,
    this.tone,
  });

  final String title;
  final String status;
  final Color? tone;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // The title wraps onto more lines so the badge keeps its full width.
        Expanded(child: Text(title, style: geoTitleStyle(context))),
        const SizedBox(width: 8),
        ConstrainedBox(
          key: const Key('route-stop-status-badge'),
          constraints: BoxConstraints(maxWidth: constraints.maxWidth * .7),
          child: GeoStatusChip(status, tone: tone, wrapLabel: true),
        ),
      ],
    ),
  );
}

class _RouteDetailFacts extends StatelessWidget {
  const _RouteDetailFacts(this.facts, {super.key});

  final Map<String, String> facts;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Wrap(
      spacing: 12,
      runSpacing: 8,
      children: [
        for (final fact in facts.entries)
          SizedBox(
            width: (constraints.maxWidth - 12) / 2,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(fact.key, style: Theme.of(context).textTheme.labelSmall),
                Text(fact.value),
              ],
            ),
          ),
      ],
    ),
  );
}
