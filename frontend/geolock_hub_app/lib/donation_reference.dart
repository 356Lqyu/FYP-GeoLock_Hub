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

/// Adds `donation_id` / `batch_id` from `get_my_claim_references` to the NGO's
/// own claim cards (`get_my_claim_cards_v2` carries neither). A reference row is
/// used only when its claim, listing and pickup type all match the card; any
/// other response leaves the cards unchanged. Display only.
List<Map<String, dynamic>> mergeClaimReferences(
  List<Map<String, dynamic>> cards,
  Object? references,
) {
  if (references is! List) return cards;
  final byClaim = <String, Map>{};
  for (final row in references) {
    if (row is Map && row['claim_id'] is String) {
      byClaim[row['claim_id'] as String] = row;
    }
  }
  return [
    for (final card in cards)
      switch (byClaim[card['claim_id']]) {
        final Map row
            when row['listing_id'] == card['listing_id'] &&
                row['source_type'] == card['source_type'] =>
          {
            ...card,
            if (card['donation_id'] == null && row['donation_id'] != null)
              'donation_id': row['donation_id'],
            if (card['batch_id'] == null && row['batch_id'] != null)
              'batch_id': row['batch_id'],
          },
        _ => card,
      },
  ];
}
