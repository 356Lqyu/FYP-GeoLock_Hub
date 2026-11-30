import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'location_picker_page.dart';
import 'location_result.dart';
import 'road_routing.dart';

/// A pickup address the donor saved for reuse.
///
/// Saved addresses live on this device only (per signed-in account). The
/// database never trusts them: a donation made from a saved address is checked
/// for road access again, and the server validates and snaps it as usual.
class SavedAddress {
  final String id;
  final String label;
  final String address;
  final double latitude;
  final double longitude;

  const SavedAddress({
    required this.id,
    required this.label,
    required this.address,
    required this.latitude,
    required this.longitude,
  });

  static SavedAddress? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id']?.toString() ?? '';
    final label = json['label']?.toString().trim() ?? '';
    final address = json['address']?.toString().trim() ?? '';
    final latitude = (json['latitude'] as num?)?.toDouble();
    final longitude = (json['longitude'] as num?)?.toDouble();
    if (id.isEmpty ||
        label.isEmpty ||
        address.isEmpty ||
        latitude == null ||
        longitude == null ||
        latitude < -90 ||
        latitude > 90 ||
        longitude < -180 ||
        longitude > 180) {
      return null;
    }
    return SavedAddress(
      id: id,
      label: label,
      address: address,
      latitude: latitude,
      longitude: longitude,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'address': address,
    'latitude': latitude,
    'longitude': longitude,
  };

  SavedAddress withLabel(String value) => SavedAddress(
    id: id,
    label: value,
    address: address,
    latitude: latitude,
    longitude: longitude,
  );

  /// The same pickup point (6 decimal places, about 0.1 m).
  bool isSamePlace(double otherLatitude, double otherLongitude) =>
      (latitude - otherLatitude).abs() < 0.0000005 &&
      (longitude - otherLongitude).abs() < 0.0000005;

  /// A location to confirm again; it carries no road-access result.
  LocationResult toLocation({RoadAccessResult? roadAccess}) => LocationResult(
    address: address,
    latitude: latitude,
    longitude: longitude,
    method: LocationSelectionMethod.savedAddress,
    roadAccess: roadAccess,
  );
}

/// Reads and writes the signed-in donor's saved addresses on this device.
class SavedAddressStore {
  static const maxAddresses = 10;
  static const maxLabelLength = 40;

  final String? Function() _currentUserId;
  final Future<SharedPreferences> Function() _preferences;

  SavedAddressStore({
    String? Function()? currentUserId,
    Future<SharedPreferences> Function()? preferences,
  }) : _currentUserId = currentUserId ?? _supabaseUserId,
       _preferences = preferences ?? SharedPreferences.getInstance;

  static String? _supabaseUserId() {
    try {
      return Supabase.instance.client.auth.currentUser?.id;
    } catch (_) {
      return null;
    }
  }

  static String _key(String userId) => 'geolock.saved_addresses.v1.$userId';

  /// The saved addresses, newest first. Empty when signed out.
  Future<List<SavedAddress>> load() async {
    final userId = _currentUserId();
    if (userId == null) return const [];
    final raw = (await _preferences()).getString(_key(userId));
    if (raw == null) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final row in decoded)
          if (SavedAddress.fromJson(row) case final SavedAddress address)
            address,
      ];
    } on FormatException {
      return const [];
    }
  }

  Future<List<SavedAddress>> _write(List<SavedAddress> addresses) async {
    final userId = _currentUserId();
    if (userId == null) throw StateError('Sign in to save addresses.');
    final saved = await (await _preferences()).setString(
      _key(userId),
      jsonEncode([for (final address in addresses) address.toJson()]),
    );
    if (!saved) throw StateError('The address could not be saved.');
    return List.unmodifiable(addresses);
  }

  /// Saves [location] under [label]. An address at the same point is
  /// replaced, so saving it again only renames it.
  Future<List<SavedAddress>> add(String label, LocationResult location) async {
    final name = label.trim();
    if (name.isEmpty) throw StateError('Enter a name for the address.');
    final current = await load();
    final others = [
      for (final address in current)
        if (!address.isSamePlace(location.latitude, location.longitude))
          address,
    ];
    if (others.length >= maxAddresses) {
      throw StateError(
        'You can save up to $maxAddresses addresses. Delete one first.',
      );
    }
    final saved = SavedAddress(
      id: const Uuid().v4(),
      label: name.length > maxLabelLength
          ? name.substring(0, maxLabelLength)
          : name,
      address: location.address.trim(),
      latitude: location.latitude,
      longitude: location.longitude,
    );
    return _write([saved, ...others]);
  }

  Future<List<SavedAddress>> rename(String id, String label) async {
    final name = label.trim();
    if (name.isEmpty) throw StateError('Enter a name for the address.');
    return _write([
      for (final address in await load())
        address.id == id
            ? address.withLabel(
                name.length > maxLabelLength
                    ? name.substring(0, maxLabelLength)
                    : name,
              )
            : address,
    ]);
  }

  Future<List<SavedAddress>> remove(String id) async => _write([
    for (final address in await load())
      if (address.id != id) address,
  ]);
}

/// A short default name for an address, e.g. its first part.
String suggestedAddressLabel(String address) {
  final first = address.split(',').first.trim();
  if (first.isEmpty) return 'Home';
  return first.length > SavedAddressStore.maxLabelLength
      ? first.substring(0, SavedAddressStore.maxLabelLength)
      : first;
}

/// Asks for the name of a saved address. Returns null when cancelled.
Future<String?> askSavedAddressLabel(
  BuildContext context, {
  required String initialLabel,
  String title = 'Save this address',
}) => showDialog<String>(
  context: context,
  builder: (_) => _SavedAddressLabelDialog(title: title, initial: initialLabel),
);

class _SavedAddressLabelDialog extends StatefulWidget {
  final String title;
  final String initial;
  const _SavedAddressLabelDialog({required this.title, required this.initial});

  @override
  State<_SavedAddressLabelDialog> createState() =>
      _SavedAddressLabelDialogState();
}

class _SavedAddressLabelDialogState extends State<_SavedAddressLabelDialog> {
  late final _label = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _label.dispose();
    super.dispose();
  }

  void _save() {
    final value = _label.text.trim();
    if (value.isNotEmpty) Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: TextField(
      controller: _label,
      autofocus: true,
      maxLength: SavedAddressStore.maxLabelLength,
      textInputAction: TextInputAction.done,
      onSubmitted: (_) => _save(),
      onChanged: (_) => setState(() {}),
      decoration: const InputDecoration(
        labelText: 'Name',
        hintText: 'e.g. Home, Office',
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      TextButton(
        onPressed: _label.text.trim().isEmpty ? null : _save,
        child: const Text('Save'),
      ),
    ],
  );
}

/// Lets the donor pick one of [addresses]. Returns null when dismissed.
Future<SavedAddress?> chooseSavedAddress(
  BuildContext context,
  List<SavedAddress> addresses,
) => showModalBottomSheet<SavedAddress>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  builder: (sheetContext) => SafeArea(
    child: ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.7,
      ),
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              'Saved addresses',
              style: Theme.of(sheetContext).textTheme.titleMedium,
            ),
          ),
          for (final address in addresses)
            ListTile(
              leading: const Icon(Icons.bookmark_outline),
              title: Text(address.label),
              subtitle: Text(
                address.address,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: () => Navigator.pop(sheetContext, address),
            ),
        ],
      ),
    ),
  ),
);

/// Donor profile page: list, add, rename and delete saved addresses.
class SavedAddressesPage extends StatefulWidget {
  final SavedAddressStore? store;

  /// Overrides the preview_location_routing RPC in the map picker (tests).
  final RoadAccessCheck? roadAccessCheck;

  const SavedAddressesPage({super.key, this.store, this.roadAccessCheck});

  @override
  State<SavedAddressesPage> createState() => _SavedAddressesPageState();
}

class _SavedAddressesPageState extends State<SavedAddressesPage> {
  late final SavedAddressStore _store = widget.store ?? SavedAddressStore();
  List<SavedAddress>? _addresses;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final addresses = await _store.load();
      if (mounted) setState(() => _addresses = addresses);
    } catch (error) {
      if (mounted) {
        setState(() {
          _addresses = const [];
          _error = 'Saved addresses could not be loaded: $error';
        });
      }
    }
  }

  Future<void> _run(Future<List<SavedAddress>> Function() change) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final addresses = await change();
      if (mounted) setState(() => _addresses = addresses);
    } catch (error) {
      if (mounted) setState(() => _error = _plain(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _plain(Object error) =>
      error is StateError ? error.message : error.toString();

  Future<void> _addAddress() async {
    final location = await Navigator.push<LocationResult>(
      context,
      MaterialPageRoute(
        builder: (_) => LocationPickerPage(
          title: 'New saved address',
          roadAccess: RoadAccessRequirement.required,
          roadAccessCheck: widget.roadAccessCheck,
        ),
      ),
    );
    if (location == null || !mounted) return;
    final label = await askSavedAddressLabel(
      context,
      initialLabel: suggestedAddressLabel(location.address),
    );
    if (label == null || !mounted) return;
    await _run(() => _store.add(label, location));
  }

  Future<void> _rename(SavedAddress address) async {
    final label = await askSavedAddressLabel(
      context,
      initialLabel: address.label,
      title: 'Rename address',
    );
    if (label == null || !mounted) return;
    await _run(() => _store.rename(address.id, label));
  }

  Future<void> _delete(SavedAddress address) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete saved address?'),
        content: Text('"${address.label}" will be removed from this device.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await _run(() => _store.remove(address.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final addresses = _addresses;
    final full =
        addresses != null && addresses.length >= SavedAddressStore.maxAddresses;
    return Scaffold(
      appBar: AppBar(title: const Text('Saved addresses')),
      body: addresses == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(
                  'Reuse a pickup address when you create a donation. '
                  'Saved addresses are kept on this device only.',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: 12),
                if (_error != null) ...[
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (addresses.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Text(
                      'No saved addresses yet.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                for (final address in addresses)
                  Card(
                    margin: const EdgeInsets.only(bottom: 10),
                    child: ListTile(
                      leading: const Icon(Icons.bookmark_outline),
                      title: Text(address.label),
                      subtitle: Text(address.address),
                      trailing: Wrap(
                        children: [
                          IconButton(
                            tooltip: 'Rename ${address.label}',
                            onPressed: _busy ? null : () => _rename(address),
                            icon: const Icon(Icons.edit_outlined),
                          ),
                          IconButton(
                            tooltip: 'Delete ${address.label}',
                            onPressed: _busy ? null : () => _delete(address),
                            icon: const Icon(Icons.delete_outline),
                          ),
                        ],
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _busy || full ? null : _addAddress,
                  icon: const Icon(Icons.add_location_alt_outlined),
                  label: const Text('Add address'),
                ),
                if (full)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      'You can save up to ${SavedAddressStore.maxAddresses} '
                      'addresses.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
              ],
            ),
    );
  }
}
