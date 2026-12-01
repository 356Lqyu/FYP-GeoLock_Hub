import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../notifications/notification_feed.dart';
import '../notifications/notification_history.dart';
import '../notifications/notification_page.dart';
import 'hub_admin_controller.dart';
import 'hub_donation_detail_page.dart';
import 'hub_listing_page.dart';
import 'hub_service.dart';

/// Preserves the legacy Hub watermark for the first verified account to read it.
class HubNotificationStore {
  HubNotificationStore._();

  static String _key(String hubId) => 'geolock.hub.notifications_seen.$hubId';
  static String _scopedKey(String hubId, String owner) =>
      'geolock.hub.notifications_seen.$hubId.$owner';

  static Future<DateTime?> lastSeen(
    String hubId, {
    required String owner,
    required bool Function() isCurrent,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!isCurrent()) return null;
      final scoped = prefs.getString(_scopedKey(hubId, owner));
      if (scoped != null) return DateTime.tryParse(scoped);
      final legacy = prefs.getString(_key(hubId));
      if (legacy == null) return null;
      final migrationKey = 'geolock.hub.notifications_seen.$hubId.legacy_owner';
      final legacyOwner = prefs.getString(migrationKey);
      if (legacyOwner != null && legacyOwner != owner) return null;
      if (legacyOwner == null && !await prefs.setString(migrationKey, owner)) {
        return null;
      }
      if (!isCurrent()) return null;
      await prefs.setString(_scopedKey(hubId, owner), legacy);
      return DateTime.tryParse(legacy);
    } catch (_) {
      return null;
    }
  }

  static Future<void> markSeen(
    String hubId,
    DateTime newest, {
    required String owner,
    required bool Function() isCurrent,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!isCurrent()) return;
      final key = _scopedKey(hubId, owner);
      final previous = DateTime.tryParse(prefs.getString(key) ?? '');
      if (previous == null || newest.isAfter(previous)) {
        await prefs.setString(key, newest.toUtc().toIso8601String());
      }
    } catch (_) {
      // Unread markers are a convenience.
    }
  }

  static Future<int> unreadCount(
    String hubId,
    List<HubActivity> items, {
    required String owner,
    required bool Function() isCurrent,
  }) => unreadTimes(
    hubId,
    items.map((item) => item.occurredAt),
    owner: owner,
    isCurrent: isCurrent,
  );

  static Future<int> unreadTimes(
    String hubId,
    Iterable<DateTime?> times, {
    required String owner,
    required bool Function() isCurrent,
  }) async {
    final seen = await lastSeen(hubId, owner: owner, isCurrent: isCurrent);
    if (!isCurrent()) return 0;
    return times
        .where((at) => at != null && (seen == null || at.isAfter(seen)))
        .length;
  }
}

NotificationHistory hubNotificationHistory(
  String hubId, {
  required bool Function() isCurrent,
  int legacyLimit = 100,
}) => NotificationHistory(
  scope: NotificationScope.hub,
  hubId: hubId,
  isCurrent: isCurrent,
  rpc: (name, params) async =>
      Supabase.instance.client.rpc(name, params: params),
  legacy: () async => (await HubService.activity(
    hubId,
    limit: legacyLimit,
  )).map(_hubEvent).toList(),
);

class HubNotificationPage extends StatefulWidget {
  const HubNotificationPage({
    super.key,
    required this.controller,
    this.activityLoader,
    this.identity,
    this.identityChanges,
  });

  final HubAdminController controller;
  final Future<List<HubActivity>> Function(String hubId)? activityLoader;
  final String? Function()? identity;
  final Stream<void>? identityChanges;

  @override
  State<HubNotificationPage> createState() => _HubNotificationPageState();
}

class _HubNotificationPageState extends State<HubNotificationPage> {
  String? get _identity =>
      widget.identity == null ? HubService.currentUserId : widget.identity!();
  late final String? _owner = _identity;
  late final String _hubId = widget.controller.hubId;
  bool _readBaseline = false;
  DateTime? _seenBefore;
  late final _history = hubNotificationHistory(_hubId, isCurrent: _isCurrent);

  bool _isCurrent() =>
      _owner != null &&
      _owner == _identity &&
      widget.controller.hubId == _hubId;

  Future<List<NotificationEvent>> _load() async =>
      (await _loadHistory(null)).items;

  Future<NotificationBatch> _loadHistory(NotificationEvent? after) async {
    final fixture = widget.activityLoader;
    final batch = fixture == null
        ? await _history.load(after: after)
        : NotificationBatch((await fixture(_hubId)).map(_hubEvent).toList());
    if (!_isCurrent() || !mounted || after != null) return batch;
    if (!_readBaseline) {
      _seenBefore = await HubNotificationStore.lastSeen(
        _hubId,
        owner: _owner!,
        isCurrent: () => mounted && _isCurrent(),
      );
      _readBaseline = true;
    }
    final newest = batch.items.firstOrNull?.occurredAt;
    if (newest != null && mounted && _isCurrent()) {
      await HubNotificationStore.markSeen(
        _hubId,
        newest,
        owner: _owner!,
        isCurrent: () => mounted && _isCurrent(),
      );
      if (mounted && _isCurrent()) widget.controller.unreadCount = 0;
    }
    return batch;
  }

  @override
  Widget build(BuildContext context) => NotificationPage(
    load: _load,
    loadHistory: _loadHistory,
    isCurrent: _isCurrent,
    identityChanges:
        widget.identityChanges ??
        (widget.identity == null
            ? Supabase.instance.client.auth.onAuthStateChange.map((_) {})
            : null),
    emptyMessage:
        'You will see drop-off bookings, received donations and NGO pickups here.',
    isNew: (item) =>
        item.occurredAt != null &&
        (_seenBefore == null || item.occurredAt!.isAfter(_seenBefore!)),
    buildDestination: (target) => switch (target.destination) {
      NotificationDestination.hubDonation => HubDonationDetailPage(
        controller: widget.controller,
        donationId: target.id,
      ),
      NotificationDestination.hubBatch => HubListingDetailPage(
        controller: widget.controller,
        batchId: target.id,
        hubName: widget.controller.hub.name,
      ),
      _ => null,
    },
  );
}

NotificationEvent _hubEvent(HubActivity activity) {
  final donation = notificationId(activity.donationId);
  final batch = notificationId(activity.batchId);
  return NotificationEvent(
    key: activity.key,
    type: activity.type,
    occurredAt: activity.occurredAt,
    title: activity.title,
    message: activity.message,
    needsAction: activity.needsAction,
    target: donation != null
        ? (destination: NotificationDestination.hubDonation, id: donation)
        : (batch == null
              ? null
              : (destination: NotificationDestination.hubBatch, id: batch)),
  );
}
