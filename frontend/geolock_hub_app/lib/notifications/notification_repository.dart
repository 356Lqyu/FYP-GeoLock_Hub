import '../ui/myt_timestamp.dart';
import 'notification_feed.dart';

enum NotificationRole { donor, ngo }

typedef NotificationRpc =
    Future<Object?> Function(String name, Map<String, dynamic> params);

/// Adapts protected reads for one captured account. No event is written here.
class NotificationRepository {
  NotificationRepository({
    required this.role,
    required this.owner,
    required this._identity,
    required this._rpc,
  });

  final NotificationRole role;
  final String owner;
  final String? Function() _identity;
  final NotificationRpc _rpc;

  bool get isCurrent => _identity() == owner;

  Future<Object?> _read(
    String name, [
    Map<String, dynamic> params = const {},
  ]) async {
    if (!isCurrent) throw StateError('Account changed.');
    final result = await _rpc(name, params);
    if (!isCurrent) throw StateError('Account changed.');
    return result;
  }

  Future<List<NotificationEvent>> load() async {
    final results = await Future.wait([
      _read(
        role == NotificationRole.donor
            ? 'get_my_donation_dashboard_v3'
            : 'get_my_claim_cards_v2',
      ),
      _read('get_my_reconciliation_cases'),
      if (role == NotificationRole.ngo) _read('get_my_routing_overview'),
    ]);
    final source = _rows(results[0]);
    final eventList = <NotificationEvent>[];
    final identities = <String, Map>{};
    final donor = role == NotificationRole.donor;
    for (final row in source) {
      final id = notificationId(row[donor ? 'donation_id' : 'claim_id']);
      if (id == null) continue;
      identities[id] = row;
      final time = parseDisplayInstant(
        row[donor ? 'created_at' : 'claimed_at'],
      );
      if (time == null) continue;
      final name = _name(row['title'], donor ? 'Your donation' : 'Your pickup');
      final path = switch (row['collection_path']) {
        'DIRECT_PICKUP' => 'Direct Household Pickup',
        'HUB_COLLECTION' => 'Community Hub drop-off',
        _ => null,
      };
      eventList.add(
        NotificationEvent(
          key: donor ? 'submitted:$id' : 'claimed:$id',
          type: donor ? 'DONATION_SUBMITTED' : 'CLAIM_CONFIRMED',
          occurredAt: time,
          title: donor ? 'Donation submitted' : 'Claim confirmed',
          message: donor
              ? (path == null
                    ? '$name was submitted.'
                    : '$name was submitted for $path.')
              : 'Your claim for $name was confirmed.',
          target: (
            destination: donor
                ? NotificationDestination.donation
                : NotificationDestination.claim,
            id: id,
          ),
        ),
      );
    }
    for (final row in _rows(results[1])) {
      final caseId = notificationId(row['case_id']);
      final claimId = notificationId(row['claim_id']);
      final targetId = donor ? notificationId(row['donation_id']) : claimId;
      final time = parseDisplayInstant(row['opened_at']);
      final current = identities[targetId];
      if (caseId == null ||
          claimId == null ||
          targetId == null ||
          time == null ||
          current == null ||
          !{'OPEN', 'MANUAL_REVIEW'}.contains(row['case_status']) ||
          (donor &&
              (row['source_type'] != 'DIRECT_DONATION' ||
                  current['collection_path'] != 'DIRECT_PICKUP')) ||
          (!donor &&
              (row['listing_id'] != current['listing_id'] ||
                  row['source_type'] != current['source_type']))) {
        continue;
      }
      eventList.add(
        NotificationEvent(
          key: 'review:$caseId',
          type: 'HANDOVER_REVIEW',
          occurredAt: time,
          title: 'Handover review opened',
          message:
              'Review the handover for ${_name(current['title'], 'this pickup')}.',
          target: (
            destination: donor
                ? NotificationDestination.donorReconciliation
                : NotificationDestination.ngoReconciliation,
            id: targetId,
          ),
        ),
      );
    }
    eventList.addAll(
      donor
          ? await _dropOffEvents(identities)
          : await _pickupStarts(results[2], identities),
    );
    if (!isCurrent) throw StateError('Account changed.');
    return orderedNotifications(eventList);
  }

  Future<List<NotificationEvent>> _dropOffEvents(
    Map<String, Map> donations,
  ) async {
    final booked = donations.entries
        .where(
          (entry) =>
              entry.value['collection_path'] == 'HUB_COLLECTION' &&
              entry.value['reservation_status'] != null,
        )
        .take(4);
    final passes = await Future.wait(
      booked.map((entry) async {
        final pass = await _read('get_my_hub_dropoff', {
          'p_donation': entry.key,
        });
        if (pass is! Map || pass['donation_id'] != entry.key) {
          throw const FormatException('Invalid owned drop-off pass.');
        }
        return pass;
      }),
    );
    final events = <NotificationEvent>[];
    for (final pass in passes) {
      final reservation = pass['reservation'];
      if (pass['collection_path'] != 'HUB_COLLECTION' || reservation is! Map) {
        continue;
      }
      final reservationId = notificationId(reservation['reservation_id']);
      if (reservationId == null) continue;
      final id = pass['donation_id'] as String;
      final name = _name(donations[id]?['title'], 'Your donation');
      final target = (destination: NotificationDestination.dropOffPass, id: id);
      if (parseDisplayInstant(reservation['reserved_at']) case final time?) {
        events.add(
          NotificationEvent(
            key: 'booked:$reservationId',
            type: 'DROP_OFF_BOOKED',
            occurredAt: time,
            title: 'Hub drop-off booked',
            message: 'A Hub drop-off was booked for $name.',
            target: target,
          ),
        );
      }
      final receivedAt = parseDisplayInstant(reservation['received_at']);
      if (reservation['status'] == 'RECEIVED' && receivedAt != null) {
        events.add(
          NotificationEvent(
            key: 'received:$reservationId',
            type: 'DONATION_RECEIVED',
            occurredAt: receivedAt,
            title: 'Donation received at Hub',
            message: 'The Hub confirmed receipt of $name.',
            target: target,
          ),
        );
      }
    }
    return events;
  }

  Future<List<NotificationEvent>> _pickupStarts(
    Object? overview,
    Map<String, Map> claims,
  ) async {
    if (overview is! Map ||
        overview['ngo_id'] != owner ||
        overview['contract'] != 'geolock.ngo-routing.v1') {
      throw const FormatException('Invalid owned route overview.');
    }
    // A bounded read of recent managed routes. Claim cards lack start times.
    final routeIds = {
      for (final row in _rows(overview['routes']))
        if ({
          'IN_PROGRESS',
          'COMPLETED',
          'ABANDONED',
        }.contains(row['route_status']))
          ?notificationId(row['route_id']),
    }.take(4);
    final routes = await Future.wait(
      routeIds.map((id) async {
        final route = await _read('get_my_authorized_route', {'p_route': id});
        if (route is! Map ||
            route['ngo_id'] != owner ||
            route['route_id'] != id ||
            route['contract'] != 'geolock.ngo-routing.v1') {
          throw const FormatException('Invalid owned route detail.');
        }
        return route;
      }),
    );
    return [
      for (final route in routes)
        for (final stop in _rows(route['stops']))
          if (notificationId(stop['task_id']) case final taskId?)
            if (claims[notificationId(stop['claim_id'])] case final claim?)
              if (parseDisplayInstant(stop['actual_started_at'])
                  case final time?)
                NotificationEvent(
                  key: 'pickup-started:$taskId',
                  type: 'PICKUP_STARTED',
                  occurredAt: time,
                  title: 'Pickup started',
                  message:
                      'Pickup started for ${_name(claim['title'], 'your claim')}.',
                  target: (
                    destination: NotificationDestination.route,
                    id: route['route_id'] as String,
                  ),
                ),
    ];
  }

  static List<Map> _rows(Object? value) {
    if (value is! List || value.any((item) => item is! Map)) {
      throw const FormatException('Invalid notification source.');
    }
    return value.cast<Map>();
  }

  static String _name(Object? value, String fallback) =>
      value is String && value.trim().isNotEmpty ? value.trim() : fallback;
}
