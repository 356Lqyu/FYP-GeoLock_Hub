/// The deployed overview exports immutable policy IDs. Unknown IDs have no
/// client-side duration limit.
const reviewedPilotPolicyId = '80db858b-93e8-4a0a-94e2-dbe14940f0a1';
const reviewedKlselHouseholdPolicyId = '0716ee28-8e69-414c-a49d-f4b47c24912d';

int? reviewedPolicyHorizon(Object? policyId) => switch (policyId) {
  reviewedPilotPolicyId || reviewedKlselHouseholdPolicyId => 240,
  _ => null,
};

String? vehicleHorizonWarning(Map<String, dynamic> vehicle, Object? policyId) {
  final horizon = reviewedPolicyHorizon(policyId);
  final duration = num.tryParse('${vehicle['max_route_duration_min']}');
  if (horizon == null || duration == null || duration <= horizon) return null;
  return '${vehicle['vehicle_label'] ?? 'Vehicle'}: maximum route duration '
      '$duration min exceeds the approved policy horizon of $horizon min. '
      'Update the vehicle before generating a route.';
}
