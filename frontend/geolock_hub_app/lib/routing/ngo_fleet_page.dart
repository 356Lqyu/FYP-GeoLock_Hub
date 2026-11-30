import 'dart:async';
import 'package:flutter/material.dart';
import 'ngo_routing_repository.dart';
import 'routing_page_support.dart';
import '../ui/geolock_role_style.dart';

const _vehicleTypes = {
  'VAN': 'Van',
  'LORRY': 'Lorry',
  'TRUCK': 'Truck',
  'CAR': 'Car',
  'OTHER': 'Other',
};

class NgoFleetPage extends StatefulWidget {
  const NgoFleetPage({super.key, this.repository});
  final NgoRoutingRepository? repository;
  @override
  State<NgoFleetPage> createState() => _NgoFleetPageState();
}

class _NgoFleetPageState extends NgoSessionPage<NgoFleetPage> {
  @override
  NgoRoutingRepository? get injectedRepository => widget.repository;
  Map<String, dynamic>? _fleet;
  @override
  Future<Object?> fetch() => repository.fleet();
  @override
  void received(Object? value) => _fleet = routingObject(value);
  @override
  void clearSessionData() => _fleet = null;

  Future<void> _edit([Map<String, dynamic>? vehicle]) async {
    if (!actionsEnabled) return;
    final owner = repository.identity;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => _VehicleForm(repository: repository, vehicle: vehicle),
      ),
    );
    if (mounted && owner == repository.identity) await reload();
  }

  Future<void> _change(Future<void> Function() action) async {
    await perform(action);
    if (mounted && error == null) await reload();
  }

  Widget _vehicleFacts(Map<String, dynamic> vehicle) {
    final facts = {
      'Capacity': '${vehicle['payload_capacity_kg']} kg',
      'Maximum duration': '${vehicle['max_route_duration_min'] ?? '—'} min',
      'Fixed cost': 'RM ${vehicle['fixed_cost_rm'] ?? '—'}',
      'Distance cost': 'RM ${vehicle['distance_cost_rm_per_km'] ?? '—'}/km',
    };
    return LayoutBuilder(
      builder: (context, constraints) => Wrap(
        spacing: 12,
        runSpacing: 8,
        children: [
          for (final fact in facts.entries)
            SizedBox(
              width: (constraints.maxWidth - 12) / 2,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(fact.key, style: Theme.of(context).textTheme.labelSmall),
                  Text(fact.value),
                ],
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      GeoRoleTheme(child: _buildRolePage(context));

  Widget _buildRolePage(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('NGO vehicles'),
      actions: [
        IconButton(
          onPressed: busy ? null : reload,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    floatingActionButton: FloatingActionButton.extended(
      onPressed: actionsEnabled ? _edit : null,
      icon: const Icon(Icons.add),
      label: const Text('Register vehicle'),
    ),
    body: RefreshIndicator(
      onRefresh: reload,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
        children: [
          if (loading || busy) const LinearProgressIndicator(),
          if (error != null)
            GeoNoticeCard(
              tone: GeoTone.warning,
              child: Text(error!, key: const Key('routing-error')),
            ),
          if (!fresh && !loading)
            GeoNoticeCard(
              tone: GeoTone.info,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Refresh the fleet to verify availability before making changes.',
                  ),
                  TextButton.icon(
                    onPressed: busy ? null : reload,
                    icon: const Icon(Icons.refresh),
                    label: const Text('Refresh fleet'),
                  ),
                ],
              ),
            ),
          if (_fleet?['fleet_outcome'] == 'NO_FEASIBLE_PLAN')
            const Card(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                  'No eligible vehicle. Route planning cannot invent a vehicle or capacity.',
                ),
              ),
            ),
          for (final v in routingRows(_fleet?['vehicles'] ?? []))
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${v['vehicle_label']}',
                                style: geoTitleStyle(context),
                              ),
                              Text(
                                '${_vehicleTypes[v['vehicle_type']] ?? v['vehicle_type'] ?? 'Incomplete vehicle'}',
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (v['active_flag'] != true)
                          const GeoStatusChip(
                            'Deactivated',
                            tone: GeoTone.neutral,
                          )
                        else if (v['eligible_for_planning'] == true)
                          const GeoStatusChip(
                            'Available',
                            tone: GeoTone.success,
                          )
                        else if (v['available_for_planning'] == false)
                          const GeoStatusChip(
                            'Unavailable',
                            tone: GeoTone.neutral,
                          )
                        else
                          const GeoStatusChip(
                            'Planning blocked',
                            tone: GeoTone.warning,
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    _vehicleFacts(v),
                    const SizedBox(height: 8),
                    Text('Depot: ${v['depot_road_node_id'] ?? 'unverified'}'),
                    if (v['active_flag'] == true &&
                        v['available_for_planning'] != false &&
                        v['eligible_for_planning'] != true)
                      const Text('Check reservations and depot verification.'),
                    if (v['active_flag'] == true) ...[
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Available for planning'),
                        value: v['available_for_planning'] == true,
                        onChanged: actionsEnabled
                            ? (available) => _change(
                                () => repository.availability(v, available),
                              )
                            : null,
                      ),
                      OutlinedButton(
                        onPressed: actionsEnabled ? () => _edit(v) : null,
                        child: const Text('Edit'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

class _VehicleForm extends StatefulWidget {
  const _VehicleForm({required this.repository, this.vehicle});
  final NgoRoutingRepository repository;
  final Map<String, dynamic>? vehicle;
  @override
  State<_VehicleForm> createState() => _VehicleFormState();
}

class _VehicleFormState extends State<_VehicleForm> {
  final _form = GlobalKey<FormState>();
  final _fields = <String, TextEditingController>{};
  bool _loading = true, _busy = false, _available = false;
  Map<String, dynamic>? _savedRegistration;
  String? _vehicleType, _legacyVehicleType;
  bool? _depotVerified;
  bool _checkingDepot = false;
  String? _error;
  late final String? _owner;
  StreamSubscription<void>? _identityChanges;
  static const _labels = {
    'p_label': 'Vehicle Name / Label',
    'p_vehicle_type': 'Vehicle Type',
    'p_capacity_kg': 'Capacity (kg)',
    'p_fixed_cost_rm': 'Fixed Cost (RM)',
    'p_distance_cost_rm_per_km': 'Distance Cost per km (RM)',
    'p_max_route_duration_min': 'Maximum Route Duration (minutes)',
  };
  static const _hints = {
    'p_label':
        'Give this vehicle a name to identify it in your fleet, e.g. Van 1.',
    'p_fixed_cost_rm': 'Estimated base operating cost per route.',
    'p_distance_cost_rm_per_km':
        'Estimated operating cost for each kilometre travelled.',
    'p_max_route_duration_min':
        'Allowed range: 30–240 minutes (30 minutes to 4 hours).',
  };

  bool get _sameOwner => _owner != null && _owner == widget.repository.identity;
  bool get _requiresDepot =>
      widget.vehicle == null ||
      widget.vehicle?['available_for_planning'] == true;
  bool get _canEdit => !_busy && _savedRegistration == null && _sameOwner;
  bool get _canSave =>
      !_busy &&
      _sameOwner &&
      (_savedRegistration != null
          ? _savedRegistrationIsValid
          : (_fields.isNotEmpty &&
                (!_requiresDepot || _depotVerified == true) &&
                _labels.keys.every(
                  (key) => _validate(key, _value(key)) == null,
                )));

  String? _value(String key) =>
      key == 'p_vehicle_type' ? _vehicleType : _fields[key]?.text;

  // A replay must send the original payload even when it predates the new UI range.
  bool get _savedRegistrationIsValid {
    final saved = _savedRegistration!;
    final duration = saved['p_max_route_duration_min'];
    return saved['p_available'] is bool &&
        duration is num &&
        duration.isFinite &&
        duration > 0 &&
        RegExp(r'^\d+(\.\d{1,3})?$').hasMatch('$duration') &&
        _labels.keys.where((key) => key != 'p_max_route_duration_min').every((
          key,
        ) {
          final value = saved[key];
          final correctType = key == 'p_label' || key == 'p_vehicle_type'
              ? value is String
              : value is num;
          return correctType && _validate(key, '$value') == null;
        });
  }

  @override
  void initState() {
    super.initState();
    _owner = widget.repository.identity;
    _identityChanges = widget.repository.identityChanges.listen((_) {
      if (mounted && _owner != widget.repository.identity) {
        for (final controller in _fields.values) {
          controller.clear();
        }
        setState(() {
          _loading = false;
          _vehicleType = null;
          _legacyVehicleType = null;
          _savedRegistration = null;
          _error = 'Account changed. Close this form and reopen it.';
        });
      }
    });
    _initialize();
  }

  Future<void> _initialize() async {
    try {
      final existing = widget.vehicle;
      final pending = existing == null
          ? await widget.repository.pendingRegistration()
          : <String, dynamic>{};
      if (!mounted || _owner != widget.repository.identity) return;
      final values = existing == null
          ? pending
          : <String, dynamic>{
              'p_label': existing['vehicle_label'],
              'p_vehicle_type': existing['vehicle_type'],
              'p_capacity_kg': existing['payload_capacity_kg'],
              'p_fixed_cost_rm': existing['fixed_cost_rm'],
              'p_distance_cost_rm_per_km': existing['distance_cost_rm_per_km'],
              'p_max_route_duration_min': existing['max_route_duration_min'],
            };
      final type = values['p_vehicle_type'] as String?;
      _vehicleType = type?.trim().isNotEmpty == true ? type : null;
      _legacyVehicleType = _vehicleTypes.containsKey(_vehicleType)
          ? null
          : _vehicleType;
      for (final key in _labels.keys.where((key) => key != 'p_vehicle_type')) {
        final value = values[key];
        final wholeDuration =
            key == 'p_max_route_duration_min' &&
            value is num &&
            value >= 30 &&
            value <= 240 &&
            value == value.toInt();
        _fields[key] = TextEditingController(
          text: wholeDuration
              ? value.toInt().toString()
              : value?.toString() ?? '',
        );
      }
      setState(() {
        _loading = false;
        if (pending.isNotEmpty) {
          final requestId = pending['p_request_id'];
          _savedRegistration = requestId is String && requestId.isNotEmpty
              ? (Map.of(pending)..remove('p_request_id'))
              : const {};
        }
        _available = pending['p_available'] == true;
      });
      if (_requiresDepot && _savedRegistration == null) await _checkDepot();
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = routingError(e);
        });
      }
    }
  }

  Future<void> _checkDepot() async {
    if (!_sameOwner || _checkingDepot) return;
    setState(() => _checkingDepot = true);
    try {
      final verified = await widget.repository.hasVerifiedVehicleDepot();
      if (mounted && _sameOwner) setState(() => _depotVerified = verified);
    } catch (error) {
      logNgoReadFailure('Vehicle depot', error);
      if (mounted && _sameOwner) setState(() => _depotVerified = null);
    } finally {
      if (mounted) setState(() => _checkingDepot = false);
    }
  }

  String? _validate(String key, String? text) {
    final value = text?.trim() ?? '';
    if (key == 'p_label') {
      if (value.isEmpty) return 'Vehicle name is required.';
      return value.length > 80 ? 'Use 80 characters or fewer.' : null;
    }
    if (key == 'p_vehicle_type') {
      if (value.isEmpty) return 'Select a vehicle type.';
      return value.length > 80 ? 'Use 80 characters or fewer.' : null;
    }
    if (key == 'p_max_route_duration_min') {
      if (value.isEmpty) return 'Maximum route duration is required.';
      if (!RegExp(r'^-?\d+$').hasMatch(value)) {
        return 'Enter a whole number of minutes.';
      }
      final duration = num.parse(value);
      if (duration < 30) return 'Minimum route duration is 30 minutes.';
      if (duration > 240) return 'Maximum route duration is 240 minutes.';
      return null;
    }
    if (value.isEmpty) {
      return switch (key) {
        'p_capacity_kg' => 'Capacity is required.',
        'p_fixed_cost_rm' => 'Fixed cost is required.',
        _ => 'Distance cost is required.',
      };
    }
    final n = num.tryParse(value);
    final capacity = key == 'p_capacity_kg';
    if (n == null || !n.isFinite || n < 0 || (capacity && n == 0)) {
      return capacity ? 'Enter a positive number.' : 'Enter zero or more.';
    }
    if (capacity && n >= 1000000000) {
      return 'Capacity must be below 1,000,000,000 kg.';
    }
    final precision = switch (key) {
      'p_fixed_cost_rm' => 2,
      'p_distance_cost_rm_per_km' => 4,
      _ => 3,
    };
    if (!RegExp('^\\d+(\\.\\d{1,$precision})?\$').hasMatch(value)) {
      return 'Use at most $precision decimal places.';
    }
    return null;
  }

  Future<void> _save() async {
    if (!_canSave) return;
    final saved = _savedRegistration;
    if (saved == null && !_form.currentState!.validate()) return;
    final fields =
        saved ??
        <String, dynamic>{
          for (final key in _labels.keys)
            key: switch (key) {
              'p_label' || 'p_vehicle_type' => _value(key)!.trim(),
              'p_max_route_duration_min' => int.parse(_value(key)!.trim()),
              _ => num.parse(_value(key)!.trim()),
            },
          if (widget.vehicle == null) 'p_available': _available,
        };
    setState(() {
      _busy = true;
      _error = null;
      if (widget.vehicle == null) _savedRegistration = fields;
    });
    try {
      if (widget.vehicle == null) {
        await widget.repository.register(fields);
      } else {
        await widget.repository.updateVehicle(widget.vehicle!, fields);
      }
      if (mounted && _owner == widget.repository.identity) {
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) setState(() => _error = routingError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _identityChanges?.cancel();
    for (final c in _fields.values) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => GeoRoleTheme(child: _buildForm());

  Widget _buildForm() => Scaffold(
    appBar: AppBar(
      title: Text(widget.vehicle == null ? 'Register vehicle' : 'Edit vehicle'),
    ),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : Form(
            key: _form,
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_error != null)
                  GeoNoticeCard(tone: GeoTone.warning, child: Text(_error!)),
                if (_savedRegistration != null)
                  GeoNoticeCard(
                    tone: GeoTone.info,
                    child: Text(
                      _savedRegistrationIsValid
                          ? 'Saved registration awaiting confirmation. Retry uses the original request and details.'
                          : 'The saved registration is incomplete and cannot be retried.',
                    ),
                  )
                else if (_sameOwner && _requiresDepot && _depotVerified != true)
                  GeoNoticeCard(
                    tone: GeoTone.info,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _checkingDepot
                              ? 'Checking your NGO depot…'
                              : _depotVerified == false
                              ? 'Verify your NGO location in your profile before saving.'
                              : 'Unable to verify your NGO depot.',
                        ),
                        if (!_checkingDepot)
                          TextButton(
                            onPressed: _checkDepot,
                            child: const Text('Check depot again'),
                          ),
                      ],
                    ),
                  ),
                for (final key in _labels.keys)
                  if (_fields.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: key == 'p_vehicle_type'
                          ? DropdownButtonFormField<String>(
                              key: ValueKey(_sameOwner),
                              initialValue: _vehicleType,
                              isExpanded: true,
                              decoration: InputDecoration(
                                labelText: _labels[key],
                              ),
                              items: [
                                for (final type in _vehicleTypes.entries)
                                  DropdownMenuItem(
                                    value: type.key,
                                    child: Text(type.value),
                                  ),
                                if (_legacyVehicleType case final legacy?)
                                  DropdownMenuItem(
                                    value: legacy,
                                    child: Text(
                                      legacy,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                              onChanged: _canEdit
                                  ? (value) =>
                                        setState(() => _vehicleType = value)
                                  : null,
                              validator: (value) => _validate(key, value),
                            )
                          : TextFormField(
                              controller: _fields[key],
                              enabled: _canEdit,
                              decoration: InputDecoration(
                                labelText: _labels[key],
                                helperText: _hints[key],
                                helperMaxLines: 3,
                              ),
                              keyboardType: key == 'p_label'
                                  ? TextInputType.text
                                  : TextInputType.numberWithOptions(
                                      decimal:
                                          key != 'p_max_route_duration_min',
                                    ),
                              autovalidateMode: _savedRegistration == null
                                  ? AutovalidateMode.onUserInteraction
                                  : AutovalidateMode.disabled,
                              onChanged: (_) => setState(() {}),
                              validator: (value) => _validate(key, value),
                            ),
                    ),
                if (widget.vehicle == null)
                  SwitchListTile(
                    title: const Text('Available for planning'),
                    value: _available,
                    onChanged: _canEdit
                        ? (v) => setState(() => _available = v)
                        : null,
                  ),
                FilledButton(
                  key: const Key('save-vehicle'),
                  onPressed: _canSave ? _save : null,
                  child: Text(
                    _busy
                        ? 'Saving…'
                        : _savedRegistration != null
                        ? 'Retry registration'
                        : 'Save Vehicle',
                  ),
                ),
              ],
            ),
          ),
  );
}
