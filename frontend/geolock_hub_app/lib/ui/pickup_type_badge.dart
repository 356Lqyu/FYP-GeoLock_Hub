import 'package:flutter/material.dart';

import '../donation_collection_path.dart';

class PickupTypeBadge extends StatelessWidget {
  const PickupTypeBadge({
    super.key,
    this.collectionPath,
    this.sourceType,
    this.fallback = const SizedBox.shrink(),
  });

  final Object? collectionPath;
  final Object? sourceType;
  final Widget fallback;

  @override
  Widget build(BuildContext context) {
    final label = collectionPathBadgeLabel(
      collectionPath,
      listingSourceType: sourceType,
    );
    if (label == null) return fallback;
    final isHub = label == 'Hub Collection';

    return DecoratedBox(
      decoration: BoxDecoration(
        color: isHub ? const Color(0xfffff5df) : const Color(0xffe4f2ed),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: isHub ? const Color(0xff795000) : const Color(0xff215b47),
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
