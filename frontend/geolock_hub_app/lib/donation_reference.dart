/// Short, readable references for donations and hub batches.
///
/// The backend has no donation display number. A reference here is the first
/// eight hex digits of the record's own UUID, the same idea the server uses for
/// hub drop-off references (`geolock_hub_reference`: the first six hex digits
/// of the reservation UUID). It tells donations with the same title apart.
/// It is not guaranteed unique and is never sent to the server: every
/// operation still uses the full UUID.
String? shortRecordReference(String prefix, Object? id) {
  final hex = '${id ?? ''}'.replaceAll('-', '').toLowerCase();
  if (!_uuidHex.hasMatch(hex)) return null;
  return '$prefix-${hex.substring(0, 8).toUpperCase()}';
}

final _uuidHex = RegExp(r'^[0-9a-f]{32}$');

/// e.g. `DN-1F0C9A2B` for a donation.
String? donationReference(Object? donationId) =>
    shortRecordReference('DN', donationId);

/// e.g. `HB-7E41D003` for a community hub batch.
String? hubBatchReference(Object? batchId) =>
    shortRecordReference('HB', batchId);

/// The reference of an NGO listing: its hub batch for a hub listing,
/// otherwise its donation.
String? listingReference(Map<dynamic, dynamic> listing) =>
    listing['source_type'] == 'HUB_BATCH'
    ? hubBatchReference(listing['batch_id'])
    : donationReference(listing['donation_id']);
