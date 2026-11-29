/// Splits a one-line address (as the map picker stores it: name, street,
/// area, city, state, postcode, country joined by commas) into short lines
/// for display. Only the presentation changes; the stored address is kept.
///
/// - repeated place names are shown once ("23, 23 Jalan Ampang" or
///   "Putrajaya, Wilayah Persekutuan Putrajaya");
/// - line 1 is the street, line 2 the area with the postcode before the town,
///   line 3 the state and country when the address names them.
List<String> addressDisplayLines(String address) {
  final parts = <String>[];
  for (final raw in address.split(',')) {
    final part = raw.trim();
    if (part.isEmpty) continue;
    if (parts.any((kept) => kept.toLowerCase() == part.toLowerCase())) continue;
    parts.add(part);
  }
  if (parts.length <= 1) return parts;

  // A part that repeats inside another part is shown only once.
  final drop = <int>{};
  for (var i = 0; i < parts.length; i++) {
    for (var j = 0; j < parts.length; j++) {
      if (i == j || drop.contains(i) || drop.contains(j)) continue;
      if (!_containsWords(parts[j], parts[i])) continue;
      // parts[i] repeats inside parts[j]. Keep the first part's fuller form
      // (house number and street) and the shorter town over a state name
      // that repeats it; otherwise drop the repetition.
      drop.add(i == 0 || i > j ? i : j);
    }
  }
  final kept = [
    for (var i = 0; i < parts.length; i++)
      if (!drop.contains(i)) parts[i],
  ];
  if (kept.length <= 1) return kept;

  final country = _countries.contains(kept.last.toLowerCase())
      ? kept.removeLast()
      : null;
  final postcodeIndex = kept.indexWhere(_postcode.hasMatch);
  final postcode = postcodeIndex > 0 ? kept.removeAt(postcodeIndex) : null;
  var street = kept.removeAt(0);
  // A bare house or unit number stays on the street line: "12, Jalan Meru".
  if (_houseNumber.hasMatch(street) && kept.isNotEmpty) {
    street = '$street, ${kept.removeAt(0)}';
  }
  final state = kept.isNotEmpty && _isState(kept.last)
      ? kept.removeLast()
      : null;

  final area = [...kept];
  String? regionPostcode;
  if (postcode != null) {
    if (area.isEmpty) {
      regionPostcode = postcode;
    } else {
      area[area.length - 1] = '$postcode ${area.last}';
    }
  }
  final region = [?regionPostcode, ?state, ?country];
  return [
    street,
    if (area.isNotEmpty) area.join(', '),
    if (region.isNotEmpty) region.join(', '),
  ];
}

bool _containsWords(String container, String part) => RegExp(
  '(^|[^0-9A-Za-z])${RegExp.escape(part.toLowerCase())}(\$|[^0-9A-Za-z])',
).hasMatch(container.toLowerCase());

final _postcode = RegExp(r'^\d{5}$');

final _houseNumber = RegExp(
  r'^(no\.?\s*)?\d[0-9a-z/-]{0,7}$',
  caseSensitive: false,
);

const _countries = {'malaysia'};

const _states = {
  'johor',
  'kedah',
  'kelantan',
  'melaka',
  'malacca',
  'negeri sembilan',
  'pahang',
  'perak',
  'perlis',
  'pulau pinang',
  'penang',
  'sabah',
  'sarawak',
  'selangor',
  'terengganu',
};

bool _isState(String part) {
  final text = part.toLowerCase();
  return _states.contains(text) || text.startsWith('wilayah persekutuan');
}
