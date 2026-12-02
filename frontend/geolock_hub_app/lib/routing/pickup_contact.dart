import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../ui/geolock_role_style.dart';
import 'reconciliation_status.dart';
import 'route_execution_controller.dart';

/// Contact for the NGO's current pickup, returned by the owner-scoped
/// `get_my_current_pickup_contact` RPC. Held in memory only, never stored.
/// Household pickups carry the donor's name and phone; hub pickups carry the
/// community hub's name and registered phone (never a batch donor's).
class PickupContact {
  const PickupContact({
    required this.taskId,
    required this.sourceType,
    this.name,
    this.phone,
  });

  factory PickupContact.fromRow(Map<String, dynamic> row) => PickupContact(
    taskId: row['task_id'] as String,
    sourceType: row['source_type'] as String?,
    name: _text(row['contact_name']),
    phone: _text(row['contact_phone']),
  );

  final String taskId;
  final String? sourceType;
  final String? name;
  final String? phone;

  bool get isHub => sourceType == 'HUB_BATCH';

  /// The number the dialer may be opened with, or null when it is missing or
  /// not a valid phone number.
  String? get dialablePhone => dialablePickupPhone(phone);
}

String? _text(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

final _dialable = RegExp(r'^\+?[0-9]{9,15}$');
final _separators = RegExp(r'[\s()\-]');

/// Same rule as the database (`geolock_normalise_phone` plus
/// `^\+?[0-9]{9,15}$`): separators removed, 9 to 15 digits, optional `+`.
String? dialablePickupPhone(Object? raw) {
  if (raw is! String) return null;
  final phone = raw.replaceAll(_separators, '');
  return _dialable.hasMatch(phone) ? phone : null;
}

/// `tel:` link that opens the dialer with the number filled in.
Uri pickupDialerUri(String phone) => Uri(scheme: 'tel', path: phone);

typedef PickupDialer = Future<bool> Function(Uri uri);

/// Opens the device's dialer with the number filled in. A `tel:` link never
/// places the call itself; the user still presses call in the dialer.
Future<bool> openPickupDialer(Uri uri) => launchUrl(uri);

/// The stop whose contact may be requested from a fresh route read, or null.
/// Mirrors the server rule (which remains the authority): an authorized
/// IN_PROGRESS route, its current stop DISPATCHED with completion allowed, and
/// no reconciliation, expiry, deferral or removal on that stop.
Map<String, dynamic>? pickupContactStop(Map<String, dynamic>? route) {
  if (route == null ||
      route['authorization_confirmed'] != true ||
      route['route_status'] != 'IN_PROGRESS') {
    return null;
  }
  final stop = RouteExecutionController.currentStop(route);
  if (stop == null ||
      stop['task_id'] is! String ||
      stop['task_status'] != 'DISPATCHED' ||
      stop['can_complete'] != true ||
      stop['detached'] == true ||
      stop['deferred_for_reconciliation'] == true ||
      stop['deferred_status'] != null ||
      stop['needs_reconciliation'] == true ||
      stop['lease_expired_pending_recovery'] == true ||
      stopHasOpenReconciliation(stop)) {
    return null;
  }
  return stop;
}

/// Compact contact panel for the current pickup card: heading, name, phone
/// and a Call action that opens the dialer. Missing details are labelled as
/// missing; Call is shown only for a valid number.
class PickupContactPanel extends StatelessWidget {
  const PickupContactPanel({
    super.key,
    required this.sourceType,
    required this.contact,
    this.dialer = openPickupDialer,
  });

  /// The stop's pickup type: decides the heading even while loading.
  final String? sourceType;

  /// The contact read: waiting, failed or loaded.
  final AsyncSnapshot<PickupContact> contact;
  final PickupDialer dialer;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(color: GeoTone.neutral);
    final data = contact.data;
    final Widget body;
    if (contact.hasError) {
      body = Text(
        'Contact unavailable. Refresh the route to try again.',
        key: const Key('pickup-contact-error'),
        style: muted,
      );
    } else if (data == null) {
      body = Row(
        key: const Key('pickup-contact-loading'),
        children: [
          const SizedBox.square(
            dimension: 14,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 8),
          Flexible(child: Text('Loading contact…', style: muted)),
        ],
      );
    } else {
      final phone = data.dialablePhone;
      final details = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            data.name ??
                (data.isHub ? 'Hub name not provided' : 'Name not provided'),
            key: const Key('pickup-contact-name'),
            style: data.name == null
                ? muted
                : theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
          ),
          const SizedBox(height: 2),
          Text(
            phone ?? 'No valid phone number',
            key: const Key('pickup-contact-phone'),
            style: phone == null ? muted : theme.textTheme.bodyMedium,
          ),
        ],
      );
      if (phone == null) {
        body = details;
      } else {
        final call = FilledButton.tonalIcon(
          key: const Key('pickup-contact-call'),
          onPressed: () => dialer(pickupDialerUri(phone)),
          icon: const Icon(Icons.call_outlined, size: 18),
          label: const Text('Call'),
          style: FilledButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 12),
          ),
        );
        body = LayoutBuilder(
          builder: (context, constraints) => constraints.maxWidth < 280
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [details, const SizedBox(height: 4), call],
                )
              : Row(
                  children: [
                    Expanded(child: details),
                    const SizedBox(width: 8),
                    call,
                  ],
                ),
        );
      }
    }
    final hub = sourceType == 'HUB_BATCH';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                hub
                    ? Icons.store_mall_directory_outlined
                    : Icons.person_outline,
                size: 18,
                color: GeoTone.neutral,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  hub ? 'Hub contact' : 'Donor contact',
                  key: const Key('pickup-contact-heading'),
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          body,
        ],
      ),
    );
  }
}
