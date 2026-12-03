/// Honest Check connection result: /health proves reachability and project
/// only. Database logins are confirmed only if the worker says it verified them
/// before it started serving.
String plannerConnectionMessage(bool? databaseVerified) =>
    databaseVerified == true
    ? 'Planner is running for this project and verified its database logins when it started. '
          'No snapshot or route was created.'
    : 'Planner is reachable for this project. This check does not confirm its database logins. '
          'No snapshot or route was created.';

/// Banner wording for a saved request a worker reported as not processed.
(String, String) notProcessedPlanningNotice(Object? failureCode) =>
    failureCode == 'VALIDATOR_DATABASE_UNAVAILABLE'
    ? (
        'Route validation unavailable',
        'The independent validator could not reach its database. The route has not been '
            'authorised or started. Try again to resend the same saved request.',
      )
    : (
        'Route request not completed',
        'The route planner could not reach its database, so this request was not completed. '
            'No route was authorised or started. Try again to resend the same saved request.',
      );

/// Banner wording for a saved request that is too old to resend (the worker
/// answered SNAPSHOT_STALE). It stays saved until the server proves it finished.
(String, String) stalePlanningNotice() => (
  'Saved route request expired',
  'This saved request is too old to send again. Open Route support and check its outcome; '
      'when the server confirms it is finished, retire it and generate a new route.',
);

/// Route Support: the plain-language summary shown for a saved planning
/// request. Identifiers and error codes live under "Technical details".
const savedPlanningSummary =
    'Your previous route request could not be confirmed. '
    'Check its status before creating another route.';

/// Route Support: what "Check request status" found, in plain language.
/// Presentation only; whether a request may be closed is decided by the
/// repository's server-evidence checks, never by this text.
String historicalOutcomeMessage(Object? outcome) => switch (outcome) {
  'EXPIRED_NO_COMMIT' =>
    'This request has expired and no route was created from it. '
        'You can close it and create a new route.',
  'EXPIRED_UNATTESTED' =>
    'This request has expired. Its route was never approved, so it can no longer be started. '
        'You can close it and create a new route.',
  'CANDIDATE_EXISTS' =>
    'A route proposal from this request is still on record, so the request is kept for now. '
        'Check again later.',
  'COMMITTED_ROUTE' =>
    'A route was already created from this request. Find it in Pickup Routes.',
  _ =>
    'The status of this request is not confirmed yet, so it is kept for now. '
        'Try checking again in a few minutes.',
};

/// Presentation only. Protected RPC flags remain the source of action authority.
String? routingFailureMessage(String? code) => switch (code) {
  'PLANNER_DATABASE_UNAVAILABLE' =>
    'The route planner could not reach its database, so this request was not completed. '
        'No route was authorised or started. Try again with the saved request.',
  'VALIDATOR_DATABASE_UNAVAILABLE' =>
    'Independent route validation is unavailable. The route has not been authorised or started. '
        'Try again with the saved request.',
  'PLANNER_HEALTH_REJECTED' =>
    'The planner did not confirm it is active for this project.',
  'PLANNER_HEALTH_TIMEOUT' => 'The planner connection check timed out.',
  'PLANNER_HEALTH_CONNECTION_FAILED' =>
    'This device could not connect to the planner.',
  'PLANNER_HEALTH_INVALID' =>
    'The planner returned an invalid health response.',
  'DATABASE_REJECTED_REQUEST' || 'UPSTREAM_REJECTED_REQUEST' =>
    'The protected routing request was rejected. Preserve it and review its outcome before trying again.',
  'VALIDATOR_REJECTED_CANDIDATE' =>
    'Independent validation rejected this route. It was not automatically authorized.',
  'ROUTING_INPUT_OR_OUTPUT_INVALID' =>
    'The planner rejected the route inputs or result. Review the original failure in Route Support.',
  'AUTHENTICATION_REQUIRED' || 'AUTHENTICATION_OR_PERMISSION_DENIED' =>
    'Your NGO session could not authorize this request. Sign in again without discarding the saved request.',
  'STALE_OR_EXPIRED_LEASE' || 'LEASE_EXPIRED' || 'LEASE_EXPIRES' =>
    'This claim has expired. Pickup is blocked; recovery or reconciliation may be required.',
  'LEASE_TOO_SHORT' || 'REMAINING_ROUTE_INFEASIBLE' =>
    'There is not enough claim time for the remaining route and safety margin. Refresh and review the affected claims.',
  'CAPACITY_VIOLATION' || 'CAPACITY' =>
    'The assigned donation load exceeds vehicle capacity. Review the selected vehicle and unserved pickups.',
  'NO_PICKUP_TASKS' || 'NO_FEASIBLE_PLAN' || 'INFEASIBLE' =>
    'No feasible pickup route was found for the eligible claims and selected vehicles.',
  'SNAPSHOT_STALE' ||
  'PLAN_STALE_TASK' ||
  'PLAN_STALE_NGO' ||
  'PLAN_STALE_VEHICLE' ||
  'UNAUTHORIZED_TASK' =>
    'The claim, donation or vehicle changed. Refresh; review the saved request before trying again.',
  'DISPATCH_WINDOW_OR_LEASE_EXPIRED' =>
    'A pickup on this route can no longer be collected before its claim deadline or pickup window. Remove it from the route, then continue.',
  'RESERVED_TASK_REQUIRES_RECONCILIATION' ||
  'STARTED_ROUTE_REQUIRES_RECONCILIATION' ||
  'RECONCILIATION_REQUIRED' =>
    'This pickup requires reconciliation. Keep the existing route and review the handover.',
  'VALIDATED_FEASIBLE_PLAN_REQUIRED' ||
  'AUTHORIZATION_RECEIPT_CONFLICT' ||
  'REQUEST_CONFLICT' =>
    'Route authorization was not confirmed. Preserve the saved request and check its outcome.',
  'COMBINED_WORKFLOW_DISABLED' =>
    'Automatic route authorization is disabled. No new planning request was sent.',
  'AUTOMATIC_AUTHORIZATION_CONTRACT_UNAVAILABLE' =>
    'Automatic route authorization is unavailable. Review the saved request in Route Support.',
  'CANDIDATE_DEADLINE_PASSED' =>
    'A claim in this route no longer has enough time left for its pickup. Nothing was reserved; generate a new route.',
  'STOP_LEASE_INSUFFICIENT' =>
    'A pickup in this route would finish too close to its claim deadline. Nothing was reserved; generate a new route.',
  'STOP_STILL_FEASIBLE' =>
    'This pickup can still be collected in time, so it was not removed. Refresh the route.',
  'STOP_ALREADY_STARTED' =>
    'This pickup has already started, so it cannot be removed from the route.',
  'STOP_ALREADY_RELEASED' =>
    'This pickup is no longer on the route. Refresh to see its current state.',
  'STOP_CUSTODY_UNCERTAIN' || 'STOP_UNDER_RECONCILIATION' =>
    'This pickup needs reconciliation, so it cannot be removed here. Open its claim details.',
  'LEASE_EXPIRED_RECOVERY_REQUIRED' =>
    'This claim has expired. It will be released automatically by recovery; refresh shortly.',
  'DETACH_REQUIRES_PER_TASK_POLICY' =>
    'This older route cannot remove individual pickups. Review the route before continuing.',
  'ROUTE_NOT_ACTIVE' || 'STOP_NOT_ON_ROUTE' =>
    'This route or pickup is no longer active. Refresh your routes.',
  'STOP_DETACH_OUTCOME_UNKNOWN' =>
    'Removing the pickup was not confirmed. Press Remove from route again: the same saved request is checked and nothing is removed twice.',
  'CANDIDATE_EXPIRED' =>
    'This generated route expired before it was started. Nothing was reserved; generate a new route.',
  'ONE_VEHICLE_ROUTE_REQUIRED' =>
    'Start Route supports one vehicle route. Select one vehicle and generate again.',
  'CANDIDATE_NOT_FOUND' || 'NOT_SNAPSHOT_OWNER' =>
    'This generated route is unavailable for your NGO. Generate a new route.',
  'ROUTE_START_NOT_CONFIRMED' =>
    'The route could not be started. Nothing was reserved or dispatched; refresh and try again.',
  'ROUTE_START_OUTCOME_UNKNOWN' =>
    'The route start was not confirmed. Press Start Route again: the same saved request is checked and never starts a second route.',
  'PICKUP_NOT_STARTED' ||
  'PREVIOUS_PICKUP_UNRESOLVED' ||
  'STOP_ORDER_REQUIRED' =>
    'Pickup is blocked. Start and complete each stop in the authorized order.',
  _ => null,
};

String claimLeaseMessage(
  Map<String, dynamic> claim, {
  required bool eligible,
  bool showEligibility = true,
}) {
  if (claim['claim_status'] == 'COMPLETED' ||
      claim['lease_status'] == 'COMPLETED') {
    return 'Claim completed. Collected goods are not available for a new pickup.';
  }
  if (claim['claim_status'] == 'RECONCILIATION_REQUIRED' ||
      claim['lease_status'] == 'RECONCILIATION_REQUIRED') {
    return 'Reconciliation required. Review the handover before planning again.';
  }
  final serverNow = DateTime.tryParse('${claim['server_now'] ?? ''}');
  final expiry = DateTime.tryParse('${claim['lease_expires_at'] ?? ''}');
  final remaining = serverNow != null && expiry != null
      ? expiry.difference(serverNow)
      : null;
  if (claim['lease_is_expired'] == true ||
      (remaining != null && remaining <= Duration.zero)) {
    return claim['lease_recovery_pending'] == true
        ? 'Claim expired — recovery pending. Pickup is blocked.'
        : 'Claim expired. Review its recovery or reconciliation status.';
  }
  final time = remaining == null
      ? 'Lease time unavailable; refresh to verify.'
      : 'Lease remaining at last refresh: ${remaining.inMinutes} min ${remaining.inSeconds % 60} sec.';
  final status =
      claim['task_status'] == 'DISPATCHED' || claim['task_status'] == 'PLANNED'
      ? 'Already assigned to a route.'
      : eligible
      ? (showEligibility ? 'Eligible for routing.' : '')
      : 'Not eligible for a new route under current backend checks.';
  return status.isEmpty ? time : '$status $time';
}

String routeOperationMessage(Map<String, dynamic> operation) {
  if (operation['status'] == 'authorized') {
    return 'A route is already authorized. Open your pickup route below.';
  }
  if (operation['status'] == 'infeasible') {
    return 'No feasible route was found. Review unserved pickups in troubleshooting.';
  }
  if (operation['phase'] == 'preflight' && operation['status'] == 'blocked') {
    return 'Route generation stopped during its initial checks. Review the saved request before trying again.';
  }
  return 'A previous route request needs review. Check its outcome before starting another request.';
}

/// Phase 2: why a generated route must be started by its deadline.
String? deadlineReasonLabel(Object? reason) => switch (reason) {
  'LEASE' => 'Limited by a claim deadline in this route.',
  'SERVICE_WINDOW' => 'Limited by an allowed pickup window in this route.',
  'HORIZON' => 'Limited by the 240-minute route limit.',
  _ => null,
};

String deadlineExpiredMessage(Object? reason) => switch (reason) {
  'LEASE' =>
    'A claim in this route no longer has enough time left. Generate a new route.',
  'SERVICE_WINDOW' =>
    'An allowed pickup window in this route has closed. Generate a new route.',
  'HORIZON' =>
    'This route would no longer finish within the route limit. Generate a new route.',
  _ => 'This generated route expired. Generate a new route to continue.',
};

/// Start Route rejections that are final for THIS generated candidate.
///
/// `authorize_and_start_my_route` raises these after rolling the whole
/// transaction back (nothing authorized or dispatched). Each one depends only
/// on facts that cannot revert for the same candidate: the database clock has
/// passed a deadline, or a claim/task/vehicle/depot changed after planning.
/// Transport failures, timeouts and unknown outcomes are never listed here.
const proposalTerminalRejections = {
  'CANDIDATE_EXPIRED',
  'CANDIDATE_DEADLINE_PASSED',
  'STOP_LEASE_INSUFFICIENT',
  'LEASE_TOO_SHORT',
  'PLAN_STALE_TASK',
  'PLAN_STALE_VEHICLE',
  'PLAN_STALE_NGO',
  'UNAUTHORIZED_TASK',
  'DISPATCH_WINDOW_OR_LEASE_EXPIRED',
  'DISPATCH_SOURCE_STALE',
  'REMAINING_ROUTE_INFEASIBLE',
};

/// Rejections that concern a pickup claim (lease timing or claim/task change),
/// as opposed to the vehicle, depot, validity window or route limit.
const _proposalClaimRejections = {
  'STOP_LEASE_INSUFFICIENT',
  'LEASE_TOO_SHORT',
  'PLAN_STALE_TASK',
  'UNAUTHORIZED_TASK',
  'DISPATCH_WINDOW_OR_LEASE_EXPIRED',
  'DISPATCH_SOURCE_STALE',
};

const proposalExpiredTitle = 'Route proposal expired';
const proposalClaimsInvalidMessage =
    'One or more pickup claims are no longer valid. This route cannot be started. '
    'Generate a new route using your remaining available pickups.';

/// Body text for an expired/unstartable proposal. [code] is a terminal Start
/// rejection (if Start was pressed); otherwise [deadlineReason] comes from
/// `get_my_route_candidate_status` once its server-clock deadline has passed.
/// [detail] is the rejection DETAIL (`CANDIDATE_DEADLINE_PASSED` carries the
/// deadline reason there).
String proposalExpiredMessage({
  String? code,
  String? detail,
  Object? deadlineReason,
}) {
  final reason = code == 'CANDIDATE_DEADLINE_PASSED'
      ? detail
      : code == null
      ? deadlineReason
      : null;
  if (_proposalClaimRejections.contains(code) || reason == 'LEASE') {
    return proposalClaimsInvalidMessage;
  }
  return switch (code) {
    'PLAN_STALE_VEHICLE' =>
      'The selected vehicle changed after this route was generated. This route cannot be started. Generate a new route.',
    'PLAN_STALE_NGO' =>
      'Your NGO depot details changed after this route was generated. This route cannot be started. Generate a new route.',
    'REMAINING_ROUTE_INFEASIBLE' =>
      'This route no longer fits its pickup windows, claim leases or depot return time. Generate a new route.',
    'CANDIDATE_EXPIRED' =>
      'This route proposal passed its validity window before it was started. Nothing was reserved. Generate a new route.',
    _ => deadlineExpiredMessage(reason),
  };
}

/// Why the proposal expired, when the backend states it precisely. Returns
/// null when the evidence does not name a specific cause.
String? proposalExpiredReason({
  String? code,
  String? detail,
  Object? deadlineReason,
}) {
  final reason = code == 'CANDIDATE_DEADLINE_PASSED'
      ? detail
      : code == null
      ? deadlineReason
      : null;
  if (reason == 'LEASE' ||
      code == 'STOP_LEASE_INSUFFICIENT' ||
      code == 'LEASE_TOO_SHORT') {
    return "Confirmed by the database: a claim's lease no longer leaves enough time for its pickup.";
  }
  if (code == 'PLAN_STALE_TASK' ||
      code == 'UNAUTHORIZED_TASK' ||
      code == 'DISPATCH_SOURCE_STALE') {
    return 'Confirmed by the database: a claim or pickup changed after this route was generated (for example it was released, cancelled or reassigned).';
  }
  if (code == 'DISPATCH_WINDOW_OR_LEASE_EXPIRED') {
    return "Confirmed by the database: the first pickup's claim lease or pickup window no longer allows it.";
  }
  if (reason == 'SERVICE_WINDOW') {
    return 'Confirmed by the database: an allowed pickup window has closed.';
  }
  return null;
}

/// Display only. [started]: the pickup is already in progress (dispatched), so it
/// can only be completed or resolved, never removed. [canRemove]: the backend
/// offers Remove from route for this stop (`can_detach`); removal is only
/// suggested then.
String stopInfeasibleMessage(
  Object? reason, {
  bool started = false,
  bool canRemove = false,
  bool canComplete = false,
}) {
  if (started) {
    final message = switch (reason) {
      'LEASE' =>
        'This pickup may not finish before its claim deadline (with the 15-minute margin).',
      'SERVICE_WINDOW' =>
        'This pickup may not finish inside the allowed pickup window.',
      'SOURCE_STALE' => 'This donation or claim changed after planning.',
      _ => 'This pickup may not go as planned.',
    };
    return canComplete
        ? '$message If you collected the items, complete the pickup.'
        : message;
  }
  final base = switch (reason) {
    'LEASE' =>
      'This pickup can no longer finish before its claim deadline (with the 15-minute margin).',
    'SERVICE_WINDOW' =>
      'This pickup can no longer finish inside the allowed pickup window.',
    'SOURCE_STALE' => 'This donation or claim changed after planning.',
    _ => 'This pickup can no longer be collected as planned.',
  };
  return canRemove ? '$base Remove it from the route to continue.' : base;
}
