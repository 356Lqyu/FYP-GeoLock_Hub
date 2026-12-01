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

Map<String, String> pickupReferenceFacts(Map<String, dynamic> pickup) {
  final reference = listingReference(pickup);
  if (reference != null) {
    return {
      if (pickup['source_type'] == 'HUB_BATCH')
        'Batch ref.': reference
      else
        'Donation ref.': reference,
    };
  }
  final listing = shortRecordReference('LS', pickup['listing_id']);
  return {'Listing ref.': ?listing};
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
