enum NotificationDestination {
  donation,
  dropOffPass,
  claim,
  donorReconciliation,
  ngoReconciliation,
  route,
  hubDonation,
  hubBatch,
}

typedef NotificationTarget = ({NotificationDestination destination, String id});

class NotificationBatch {
  const NotificationBatch(this.items, {this.next});

  final List<NotificationEvent> items;
  final NotificationEvent? next;
}

class NotificationEvent {
  const NotificationEvent({
    required this.key,
    required this.type,
    required this.occurredAt,
    required this.title,
    required this.message,
    this.target,
    this.needsAction = false,
  });

  final String key, type, title, message;
  final DateTime? occurredAt;
  final NotificationTarget? target;
  final bool needsAction;
}

final _notificationId = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  caseSensitive: false,
);

String? notificationId(Object? value) =>
    value is String && _notificationId.hasMatch(value) ? value : null;

List<NotificationEvent> orderedNotifications(
  Iterable<NotificationEvent> items,
) {
  final ordered = items.toList()
    ..sort((a, b) {
      final aTime = a.occurredAt;
      final bTime = b.occurredAt;
      final timeOrder = aTime == null
          ? (bTime == null ? 0 : 1)
          : (bTime == null ? -1 : bTime.compareTo(aTime));
      return timeOrder == 0 ? a.key.compareTo(b.key) : timeOrder;
    });
  final seen = <String>{};
  return ordered.where((item) => seen.add(item.key)).toList(growable: false);
}

String notificationGroup(DateTime? time, DateTime now) {
  if (time == null) return 'Earlier';
  DateTime malaysiaDay(DateTime instant) {
    final local = instant.toUtc().add(const Duration(hours: 8));
    return DateTime.utc(local.year, local.month, local.day);
  }

  final days = malaysiaDay(now).difference(malaysiaDay(time)).inDays;
  return days < 7 ? 'This week' : 'Earlier';
}
