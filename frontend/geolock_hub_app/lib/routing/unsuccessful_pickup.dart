import 'package:flutter/material.dart';

/// Reasons accepted by `report_my_unsuccessful_pickup` (same codes as the DB check).
const unsuccessfulPickupReasons = <String, String>{
  'SOURCE_UNAVAILABLE': 'Donor or hub unavailable',
  'ITEMS_NOT_READY': 'Items not ready',
  'HANDOVER_REFUSED': 'Handover refused',
  'OTHER': 'Other reason',
};

const unsuccessfulPickupOrigin = 'NGO_REPORTED_NO_HANDOVER';

String unsuccessfulPickupReasonLabel(Object? code) =>
    unsuccessfulPickupReasons[code] ?? 'Unsuccessful pickup';

/// One line for a reconciliation case the NGO opened with an unsuccessful
/// pickup report; null for any other case.
String? unsuccessfulPickupReportLine(Map<String, dynamic> row) =>
    row['origin'] == unsuccessfulPickupOrigin
    ? 'NGO reported an unsuccessful pickup: '
          '${unsuccessfulPickupReasonLabel(row['report_reason'])}.'
    : null;

/// Asks the NGO why the dispatched pickup could not be collected. Returns the
/// reason code, or null when cancelled. Nothing is released by the report.
Future<String?> showUnsuccessfulPickupSheet(
  BuildContext context, {
  required bool hub,
}) => showModalBottomSheet<String>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  builder: (context) => _UnsuccessfulPickupSheet(hub: hub),
);

class _UnsuccessfulPickupSheet extends StatefulWidget {
  const _UnsuccessfulPickupSheet({required this.hub});
  final bool hub;
  @override
  State<_UnsuccessfulPickupSheet> createState() =>
      _UnsuccessfulPickupSheetState();
}

class _UnsuccessfulPickupSheetState extends State<_UnsuccessfulPickupSheet> {
  String? _reason;

  @override
  Widget build(BuildContext context) {
    final counterpart = widget.hub ? 'hub admin' : 'donor';
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Report unsuccessful pickup',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              'Nothing is released by this report. The $counterpart is asked '
              'to confirm that no handover happened. The donation is released '
              'only if you both agree. Other pickups stay paused until then, '
              'and you must confirm the vehicle is back at the depot before '
              'continuing.',
              key: const Key('unsuccessful-pickup-explanation'),
            ),
            const SizedBox(height: 8),
            for (final entry in unsuccessfulPickupReasons.entries)
              ListTile(
                key: Key('unsuccessful-reason-${entry.key}'),
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  _reason == entry.key
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                ),
                title: Text(entry.value),
                selected: _reason == entry.key,
                onTap: () => setState(() => _reason = entry.key),
              ),
            const SizedBox(height: 8),
            FilledButton(
              key: const Key('submit-unsuccessful-pickup'),
              onPressed: _reason == null
                  ? null
                  : () => Navigator.of(context).pop(_reason),
              child: const Text('Report'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );
  }
}
