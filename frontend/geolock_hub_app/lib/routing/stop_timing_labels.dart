import '../ui/myt_timestamp.dart';

/// Display-only wording for a route stop's planned time.
///
/// The planner times pickup tasks one after another: a stop's planned arrival
/// is the previous stop's finish plus the drive between them. When consecutive
/// stops share exactly the same pickup coordinates that drive is zero, so a
/// later stop's planned time is when its own pickup is scheduled, after the
/// earlier pickups there are done; the vehicle reached the location earlier.
///
/// These helpers only choose labels. They never change a timestamp, a service
/// duration, the stop order, a claim deadline or any feasibility check.
const plannedArrivalLabel = 'Planned arrival';
const scheduledPickupTimeLabel = 'Scheduled pickup time';
const scheduledPickupStartLabel = 'Scheduled pickup start';
const expectedPickupDoneLabel = 'Expected pickup done';
const sameLocationSequenceText =
    'Pickups at this location are handled one after another.';

class StopTimingLabel {
  const StopTimingLabel(this.label, [this.sameLocationNote]);

  /// Label for the stop's stored `planned_arrival` timestamp.
  final String label;

  /// Set only for the second and later stops of a consecutive same-location
  /// run, e.g. "Same location as Stop 2 — the vehicle is already here." or
  /// "Originally scheduled after Stop 2, which was removed from this route."
  final String? sameLocationNote;
}

double? _coordinate(Object? value) =>
    value is num && value.isFinite ? value.toDouble() : null;

(double, double)? _pickupPoint(Map<String, dynamic> stop) {
  final latitude = _coordinate(stop['pickup_latitude']);
  final longitude = _coordinate(stop['pickup_longitude']);
  return latitude == null || longitude == null ? null : (latitude, longitude);
}

int? _order(Map<String, dynamic> stop) {
  final value = stop['stop_order'];
  if (value is int) return value;
  if (value is num && value.isFinite && value == value.roundToDouble()) {
    return value.toInt();
  }
  return null;
}

/// True only when the data shows no wait for the pickup window: the stop's
/// window is known to be open at its planned time. Without that evidence the
/// planned time is not called a "start".
bool pickupStartConfirmed(Map<String, dynamic> stop) {
  final planned = parseDisplayInstant(stop['planned_arrival']);
  final opens = parseDisplayInstant(stop['pickup_window_start']);
  return planned != null && opens != null && !opens.isAfter(planned);
}

/// True when stop numbers form one unbroken run, e.g. 2, 3, 4.
bool consecutiveStopNumbers(List<int> numbers) {
  if (numbers.length < 2) return false;
  for (var i = 1; i < numbers.length; i++) {
    if (numbers[i] != numbers[i - 1] + 1) return false;
  }
  return true;
}

/// "Stop 2", "Stops 2 and 3", "Stops 2–4"; a list that skips numbers (a
/// removed stop between them) is written out: "Stops 2, 4 and 5".
String _stopsText(List<int> numbers) {
  if (numbers.length == 1) return 'Stop ${numbers.single}';
  if (numbers.length == 2) return 'Stops ${numbers.first} and ${numbers.last}';
  if (consecutiveStopNumbers(numbers)) {
    return 'Stops ${numbers.first}–${numbers.last}';
  }
  final head = numbers.sublist(0, numbers.length - 1).join(', ');
  return 'Stops $head and ${numbers.last}';
}

/// A stop that was removed from the route (backend `detached: true`).
bool _removed(Map<String, dynamic> stop) => stop['detached'] == true;

/// A stop that is still an active pickup on this route (planned, in progress
/// or collected). Removed, deferred, resolved-uncollected, expired-awaiting-
/// recovery and reconciliation stops are not: the route state does not show
/// that the vehicle is (or was) there for them.
bool _activePickup(Map<String, dynamic> stop) =>
    !_removed(stop) &&
    stop['deferred_status'] == null &&
    stop['deferred_for_reconciliation'] != true &&
    stop['needs_reconciliation'] != true &&
    stop['lease_expired_pending_recovery'] != true;

/// Label for [stop]'s stored planned time within [routeStops] (the whole
/// route, including removed stops, which keep their original planned time).
///
/// A stop keeps "Planned arrival" unless the stop immediately before it in
/// route order has exactly the same pickup coordinates. Missing or withheld
/// coordinates, gaps in the order and duplicate stop numbers all keep the
/// plain label, so separate visits are never described as one continuous one.
///
/// Within a run of consecutive same-location stops, the stored time of a later
/// stop is its own scheduled pickup in the original plan. The note then says:
/// - "Same location as Stop N — the vehicle is already here." naming only the
///   earlier stops that are still active pickups;
/// - "Originally scheduled after Stop N, which was removed from this route."
///   when no earlier stop there is active and some were removed (this makes no
///   claim about whether the vehicle visited the location);
/// - nothing when the earlier stops are inactive for another reason, or when
///   [stop] itself is no longer an active pickup.
StopTimingLabel stopTimingLabel(
  Map<String, dynamic> stop,
  Iterable<Map<String, dynamic>> routeStops,
) {
  const plain = StopTimingLabel(plannedArrivalLabel);
  final order = _order(stop);
  final here = _pickupPoint(stop);
  if (order == null || here == null) return plain;
  final byOrder = <int, List<Map<String, dynamic>>>{};
  for (final s in routeStops) {
    final o = _order(s);
    if (o != null) (byOrder[o] ??= []).add(s);
  }
  if (byOrder[order]?.length != 1) return plain;
  final active = <int>[];
  final removed = <int>[];
  var any = false;
  for (var previous = order - 1; ; previous--) {
    final matches = byOrder[previous];
    if (matches == null ||
        matches.length != 1 ||
        _pickupPoint(matches.single) != here) {
      break;
    }
    any = true;
    if (_activePickup(matches.single)) {
      active.insert(0, previous);
    } else if (_removed(matches.single)) {
      removed.insert(0, previous);
    }
  }
  if (!any) return plain;
  final label = pickupStartConfirmed(stop)
      ? scheduledPickupStartLabel
      : scheduledPickupTimeLabel;
  if (!_activePickup(stop)) return StopTimingLabel(label);
  if (active.isNotEmpty) {
    return StopTimingLabel(
      label,
      'Same location as ${_stopsText(active)} — the vehicle is already here.',
    );
  }
  if (removed.isNotEmpty) {
    final which = removed.length == 1 ? 'which was' : 'which were';
    return StopTimingLabel(
      label,
      'Originally scheduled after ${_stopsText(removed)}, $which removed from this route.',
    );
  }
  return StopTimingLabel(label);
}
