import '../claim_card.dart';
import 'ngo_routing_repository.dart';

/// Display only. These pickups are NOT routing eligibility: Generate Route
/// still plans only what `get_my_routing_overview().eligible_tasks` admits.
///
/// An "other" claimed pickup is a claim card that the server reports as a
/// valid active claim (claim and lease ACTIVE, lease not expired by server
/// time), whose task is still CONFIRMED (not PLANNED, DISPATCHED or
/// COLLECTED), that is not in `eligible_tasks`, and that is not an attached
/// stop of a loaded route. Returns nothing while eligibility is unknown.
List<ClaimCard> otherClaimedPickups({
  required Map<String, dynamic>? overview,
  required List<Map<String, dynamic>> claims,
  required Iterable<Map<String, dynamic>> routeDetails,
}) {
  if (overview == null) return const [];
  final List<Map<String, dynamic>> eligible;
  try {
    eligible = routingRows(overview['eligible_tasks'] ?? []);
  } on FormatException {
    return const [];
  }
  final eligibleClaims = eligible.map((t) => t['claim_id']).toSet();
  final routed = <Object?>{};
  for (final detail in routeDetails) {
    final Object? stops = detail['stops'];
    if (stops is! List) continue;
    for (final stop in stops) {
      if (stop is Map && stop['detached'] != true) routed.add(stop['claim_id']);
    }
  }
  return claims
      .map(ClaimCard.fromJson)
      .where(
        (card) =>
            card.isValidActive &&
            card.taskStatus == 'CONFIRMED' &&
            !eligibleClaims.contains(card.claimId) &&
            !routed.contains(card.claimId),
      )
      .toList(growable: false);
}

/// General guidance only: the claim-card RPC returns no exclusion reason, so
/// this never states why a specific pickup was excluded.
String otherClaimedPickupNote(ClaimCard card) {
  final rule = switch (card.sourceType) {
    'DIRECT_DONATION' =>
      'Household pickups must finish between 09:00 and 18:00 MYT.',
    'HUB_BATCH' =>
      "Hub batch pickups must finish within the hub's operating hours.",
    _ => 'Pickups must finish within their permitted pickup hours.',
  };
  return '$rule Route planning looks four hours ahead, so this pickup may '
      'become plannable later. Lease time, claim, listing or donation checks '
      'can also prevent planning; the exact reason is not shown here.';
}

String otherClaimedPickupType(ClaimCard card) => switch (card.sourceType) {
  'DIRECT_DONATION' => 'Household pickup',
  'HUB_BATCH' => 'Hub batch',
  _ => 'Pickup',
};
