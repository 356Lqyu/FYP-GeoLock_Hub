import 'dart:async';

import 'package:flutter/material.dart';

import '../hub_admin/hub_widgets.dart';
import 'notification_feed.dart';

class NotificationBell extends StatelessWidget {
  const NotificationBell({
    super.key,
    required this.onPressed,
    this.unreadCount = 0,
  });

  final VoidCallback onPressed;
  final int unreadCount;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: 'Notifications',
    onPressed: onPressed,
    icon: Badge(
      isLabelVisible: unreadCount > 0,
      label: Text(unreadCount > 99 ? '99+' : '$unreadCount'),
      child: const Icon(Icons.notifications_none),
    ),
  );
}

class NotificationPage extends StatefulWidget {
  const NotificationPage({
    super.key,
    required this.load,
    required this.isCurrent,
    required this.buildDestination,
    this.loadHistory,
    this.identityChanges,
    this.isNew,
    this.emptyMessage,
    this.now = DateTime.now,
  });

  final Future<List<NotificationEvent>> Function() load;
  final Future<NotificationBatch> Function(NotificationEvent?)? loadHistory;
  final bool Function() isCurrent;
  final Widget? Function(NotificationTarget) buildDestination;
  final Stream<void>? identityChanges;
  final bool Function(NotificationEvent)? isNew;
  final String? emptyMessage;
  final DateTime Function() now;

  @override
  State<NotificationPage> createState() => _NotificationPageState();
}

class _NotificationPageState extends State<NotificationPage> {
  late Future<NotificationBatch> _items;
  NotificationBatch? _more;
  bool _loadingMore = false;
  bool _moreFailed = false;
  StreamSubscription<void>? _identity;
  bool _scopeLost = false;

  bool get _allowed => !_scopeLost && widget.isCurrent();

  @override
  void initState() {
    super.initState();
    _identity = widget.identityChanges?.listen((_) {
      if (mounted && !_allowed) setState(() => _scopeLost = true);
    });
    _items = _load();
  }

  @override
  void dispose() {
    _identity?.cancel();
    super.dispose();
  }

  Future<NotificationBatch> _load() async {
    if (!_allowed) return const NotificationBatch([]);
    try {
      final history = widget.loadHistory;
      final batch = history == null
          ? NotificationBatch(await widget.load())
          : await history(null);
      return _allowed ? batch : const NotificationBatch([]);
    } catch (_) {
      if (!_allowed) return const NotificationBatch([]);
      throw Exception('Notifications are temporarily unavailable.');
    }
  }

  Future<void> _refresh() async {
    final items = _load();
    setState(() {
      _items = items;
      _more = null;
      _loadingMore = false;
      _moreFailed = false;
    });
    try {
      await items;
    } catch (_) {
      // HubRefreshList renders the error and retry action.
    }
  }

  Future<void> _loadMore(NotificationEvent after) async {
    final history = widget.loadHistory;
    if (!_allowed || _loadingMore || history == null) return;
    final first = _items;
    setState(() {
      _loadingMore = true;
      _moreFailed = false;
    });
    try {
      final batch = await history(after);
      if (!mounted || !_allowed || first != _items) return;
      setState(() {
        _more = NotificationBatch([
          ...?_more?.items,
          ...batch.items,
        ], next: batch.next);
      });
    } catch (_) {
      if (!mounted || !_allowed || first != _items) return;
      setState(() => _moreFailed = true);
    } finally {
      if (mounted && _allowed && first == _items) {
        setState(() => _loadingMore = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Notifications')),
    body: !_allowed
        ? const Center(child: Text('Account changed. Reopen Notifications.'))
        : HubRefreshList<NotificationBatch>(
            future: _items,
            onRefresh: _refresh,
            builder: (context, batch) {
              final items = orderedNotifications([
                ...batch.items,
                ...?_more?.items,
              ]);
              if (items.isEmpty) {
                return [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Column(
                      children: [
                        const Text('No notifications yet'),
                        if (widget.emptyMessage case final message?)
                          Text(message, textAlign: TextAlign.center),
                      ],
                    ),
                  ),
                ];
              }
              final now = widget.now();
              final children = <Widget>[];
              String? group;
              for (final event in items) {
                final next = notificationGroup(event.occurredAt, now);
                if (next != group) {
                  group = next;
                  children.add(HubSectionTitle(next));
                }
                final target = event.target;
                final destination = target == null
                    ? null
                    : widget.buildDestination(target);
                children.add(
                  _NotificationCard(
                    event: event,
                    isNew: widget.isNew?.call(event) ?? false,
                    onTap: destination == null
                        ? null
                        : () {
                            if (!_allowed) return;
                            Navigator.push<void>(
                              context,
                              MaterialPageRoute(
                                builder: (_) => StreamBuilder<void>(
                                  stream: widget.identityChanges,
                                  builder: (_, _) => _allowed
                                      ? destination
                                      : const Scaffold(
                                          body: Center(
                                            child: Text('Account changed.'),
                                          ),
                                        ),
                                ),
                              ),
                            );
                          },
                  ),
                );
              }
              final nextPage = _more == null ? batch.next : _more!.next;
              if (nextPage != null) {
                children.add(
                  TextButton(
                    onPressed: _loadingMore ? null : () => _loadMore(nextPage),
                    child: Text(
                      _loadingMore
                          ? 'Loading earlier notifications…'
                          : _moreFailed
                          ? 'Retry loading earlier notifications'
                          : 'Load earlier notifications',
                    ),
                  ),
                );
              }
              return children;
            },
          ),
  );
}

class _NotificationCard extends StatelessWidget {
  const _NotificationCard({
    required this.event,
    required this.isNew,
    required this.onTap,
  });

  final NotificationEvent event;
  final bool isNew;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final (icon, color) = switch (event.type) {
      'DONATION_SUBMITTED' => (
        Icons.volunteer_activism_outlined,
        HubColors.green,
      ),
      'CLAIM_CONFIRMED' => (
        Icons.assignment_turned_in_outlined,
        HubColors.blue,
      ),
      'DONATION_CLAIMED' => (
        Icons.assignment_turned_in_outlined,
        HubColors.blue,
      ),
      'CLAIM_EXPIRED' ||
      'CLAIM_RELEASED' => (Icons.event_busy, HubColors.amber),
      'DONATION_COLLECTED' ||
      'PICKUP_COLLECTED' => (Icons.check_circle_outline, HubColors.green),
      'ROUTE_AUTHORIZED' ||
      'ROUTE_STARTED' ||
      'ROUTE_COMPLETED' ||
      'ROUTE_CLOSED' => (Icons.route_outlined, HubColors.blue),
      'HANDOVER_STATEMENT_RECEIVED' ||
      'HANDOVER_RESOLVED' => (Icons.fact_check_outlined, HubColors.blue),
      _ => hubActivityStyle(event.type),
    };
    final absolute = hubDateTime(event.occurredAt);
    final relative = hubAgo(event.occurredAt);
    return HubCard(
      onTap: onTap,
      color: isNew ? const Color(0xfff6fcfa) : null,
      borderColor: isNew ? color.withValues(alpha: .35) : null,
      padding: const EdgeInsets.all(12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: color.withValues(alpha: .12),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: color, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        event.title,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                    if (isNew)
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: color,
                          shape: BoxShape.circle,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(event.message),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      relative.isEmpty ? absolute : '$absolute · $relative',
                      style: Theme.of(
                        context,
                      ).textTheme.bodySmall?.copyWith(color: HubColors.muted),
                    ),
                    if (event.needsAction)
                      const HubStatusChip(
                        'Action needed',
                        color: HubColors.amber,
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
