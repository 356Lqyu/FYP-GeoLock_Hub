import 'package:flutter/material.dart';

import '../donation_reference.dart';
import '../ui/geolock_role_style.dart';

String pickupTitle(Map<String, dynamic> pickup) {
  final title = pickup['title'];
  if (title is String && title.trim().isNotEmpty) return title;
  return pickup['source_type'] == 'HUB_BATCH'
      ? 'Community Hub Batch'
      : 'Pickup';
}

String pickupType(Object? sourceType) => switch (sourceType) {
  'DIRECT_DONATION' => 'Direct Pickup',
  'HUB_BATCH' => 'Hub Collection',
  _ => 'Unavailable',
};

/// The pickup's reference exactly as My Claims shows it: the hub batch's
/// `HB-` reference for a hub collection, the donation's `DN-` reference for a
/// household pickup (see `donation_reference.dart`). The `batch_id` /
/// `donation_id` come from the NGO's own claim (`get_my_claim_references` or
/// the claimed-listing detail), never from the task or listing UUID.
String? pickupReference(Map<String, dynamic> pickup) =>
    switch (pickup['source_type']) {
      'HUB_BATCH' => hubBatchReference(pickup['batch_id']),
      'DIRECT_DONATION' => donationReference(pickup['donation_id']),
      _ => null,
    };

/// Label of [pickupReference] for the pickup's type.
String pickupReferenceLabel(Object? sourceType) =>
    sourceType == 'HUB_BATCH' ? 'Batch ref.' : 'Donation ref.';

/// One reference fact for a pickup card. When the batch/donation reference is
/// not available, says so and keeps the listing reference as a secondary hint.
Map<String, String> pickupReferenceFacts(Map<String, dynamic> pickup) {
  final type = pickup['source_type'];
  final reference = pickupReference(pickup);
  if (reference != null) return {pickupReferenceLabel(type): reference};
  final listing = shortRecordReference('LS', pickup['listing_id']);
  if (type != 'HUB_BATCH' && type != 'DIRECT_DONATION') {
    return {'Listing ref.': ?listing};
  }
  return {pickupReferenceLabel(type): 'Unavailable', 'Listing ref.': ?listing};
}

class PickupThumbnail extends StatefulWidget {
  const PickupThumbnail({super.key, required this.path, required this.resolve});

  final String path;
  final Future<String> Function(String path) resolve;

  @override
  State<PickupThumbnail> createState() => _PickupThumbnailState();
}

class _PickupThumbnailState extends State<PickupThumbnail> {
  late Future<String> _url = _load();

  Future<String> _load() => Future.sync(() => widget.resolve(widget.path));

  @override
  void didUpdateWidget(covariant PickupThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path || oldWidget.resolve != widget.resolve) {
      _url = _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    const size = 48.0;
    const placeholder = Icon(
      Icons.inventory_2_outlined,
      color: GeoTone.neutral,
    );
    return SizedBox.square(
      dimension: size,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: FutureBuilder<String>(
          key: ObjectKey(_url),
          future: _url,
          builder: (context, snapshot) {
            final url = snapshot.data;
            if (url == null || url.isEmpty) return placeholder;
            return Image.network(
              url,
              fit: BoxFit.cover,
              semanticLabel: 'Pickup photo',
              errorBuilder: (_, _, _) => placeholder,
            );
          },
        ),
      ),
    );
  }
}
