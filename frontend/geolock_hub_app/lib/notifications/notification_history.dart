import 'package:supabase_flutter/supabase_flutter.dart';

import '../ui/myt_timestamp.dart';
import 'notification_feed.dart';
import 'notification_repository.dart';

enum NotificationScope {
  donor('DONOR', {
    NotificationDestination.donation,
    NotificationDestination.dropOffPass,
    NotificationDestination.donorReconciliation,
  }),
  ngo('NGO', {
    NotificationDestination.claim,
    NotificationDestination.route,
    NotificationDestination.ngoReconciliation,
  }),
  hub('HUB_ADMIN', {
    NotificationDestination.hubDonation,
    NotificationDestination.hubBatch,
  });

  const NotificationScope(this.role, this.destinations);

  final String role;
  final Set<NotificationDestination> destinations;
}

class NotificationHistory {
  NotificationHistory({
    required this.scope,
    required this.isCurrent,
    required this.rpc,
    required this.legacy,
    this.hubId,
  });

  final NotificationScope scope;
  final bool Function() isCurrent;
  final NotificationRpc rpc;
  final Future<List<NotificationEvent>> Function() legacy;
  final String? hubId;

  Future<NotificationBatch> load({
    NotificationEvent? after,
    int pageSize = 50,
  }) async {
    if (!isCurrent()) throw StateError('Account changed.');
    final size = pageSize.clamp(1, 99);
    final Object? result;
    try {
      result = await rpc('get_my_notification_feed', {
        'p_role': scope.role,
        'p_hub': hubId,
        'p_limit': size + 1,
        'p_before_at': after?.occurredAt?.toUtc().toIso8601String(),
        'p_before_id': after?.key,
      });
    } on PostgrestException catch (error) {
      if (after != null ||
          error.code != 'PGRST202' ||
          !error.message.contains('public.get_my_notification_feed')) {
        rethrow;
      }
      if (!isCurrent()) throw StateError('Account changed.');
      final items = await legacy();
      if (!isCurrent()) throw StateError('Account changed.');
      return NotificationBatch(items);
    }
    if (!isCurrent()) throw StateError('Account changed.');
    if (result is! List || result.length > size + 1) {
      throw const FormatException('Invalid notification page.');
    }
    final events = result.map(_event).take(size).toList(growable: false);
    return NotificationBatch(
      events,
      next: result.length > size ? events.last : null,
    );
  }

  NotificationEvent _event(Object? value) {
    if (value is! Map ||
        value['event_id'] is! String ||
        (value['event_id'] as String).isEmpty ||
        value['event_type'] is! String ||
        value['title'] is! String ||
        value['message'] is! String ||
        value['needs_action'] is! bool) {
      throw const FormatException('Invalid notification.');
    }
    final time = parseDisplayInstant(value['occurred_at']);
    if (time == null) throw const FormatException('Invalid notification time.');
    final kind = value['target_type'];
    final id = notificationId(value['target_id']);
    final destination = scope.destinations
        .where((destination) => destination.name == kind)
        .firstOrNull;
    return NotificationEvent(
      key: value['event_id'] as String,
      type: value['event_type'] as String,
      occurredAt: time,
      title: value['title'] as String,
      message: value['message'] as String,
      needsAction: value['needs_action'] as bool,
      target: id != null && destination != null
          ? (destination: destination, id: id)
          : null,
    );
  }
}
