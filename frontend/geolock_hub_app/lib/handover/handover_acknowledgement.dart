import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../donation_reference.dart';
import '../ui/geolock_role_style.dart' show GeoTone;
import '../ui/myt_timestamp.dart';

/// Post-completion handover acknowledgement (simplified Task B).
///
/// The NGO completes a pickup exactly as before. Afterwards the donor (direct
/// household pickup) or hub admin (each hub batch) says once whether the items
/// were handed over. A NO is a dispute the NGO may answer once. Nothing here
/// changes stock, claims or routes; silence is shown as "Not confirmed".

typedef HandoverRpc =
    Future<Object?> Function(String name, Map<String, dynamic> params);

enum HandoverViewer {
  donor('DONOR'),
  ngo('NGO'),
  hubAdmin('HUB_ADMIN');

  const HandoverViewer(this.role);
  final String role;
}

/// Reasons a donor or hub admin can give for "not handed over".
const handoverDisputeReasons = <String, String>{
  'NGO_DID_NOT_ARRIVE': 'NGO did not arrive',
  'ITEMS_STILL_HERE': 'Items are still here',
  'PARTIAL_HANDOVER': 'Only part was handed over',
  'OTHER': 'Other reason',
};

String handoverReasonLabel(Object? code) =>
    handoverDisputeReasons[code] ?? 'No reason given';

class HandoverAcknowledgement {
  HandoverAcknowledgement(this.row);
  final Map<String, dynamic> row;

  String get claimId => row['claim_id'] as String;
  bool get isHub => row['source_type'] == 'HUB_BATCH';
  String get status => '${row['status'] ?? ''}';
  String? get disputeState => row['dispute_state'] as String?;
  bool get canAcknowledge => row['can_acknowledge'] == true;
  bool get canRespond => row['can_respond'] == true;
  String get ngoName => '${row['ngo_name'] ?? 'The NGO'}';
  String get title => '${row['title'] ?? (isHub ? 'Hub batch' : 'Donation')}';
  String get counterpart => isHub ? 'hub admin' : 'donor';
  String get counterpartTitle => isHub ? 'Hub Admin' : 'Donor';

  /// Same HB-/DN- reference as My Claims (computed from the record UUID).
  String get reference =>
      (isHub
          ? hubBatchReference(row['batch_id'])
          : donationReference(row['donation_id'])) ??
      '${row['reference'] ?? ''}';

  String? time(String key) => mytTimestamp(row[key]);
}

/// Label, icon and tone of an acknowledgement status. Never green without an
/// explicit YES.
({String label, IconData icon, Color color}) handoverStatusStyle(
  String status, [
  String? disputeState,
]) => switch (status) {
  'AWAITING_CONFIRMATION' => (
    label: 'Awaiting confirmation',
    icon: Icons.hourglass_top,
    color: GeoTone.warning,
  ),
  'CONFIRMED' => (
    label: 'Handover confirmed',
    icon: Icons.verified_outlined,
    color: GeoTone.success,
  ),
  'RECONCILED_CONFIRMED' => (
    label: 'Handover confirmed',
    icon: Icons.verified_outlined,
    color: GeoTone.success,
  ),
  'UNACKNOWLEDGED' => (
    label: 'Not confirmed',
    icon: Icons.help_outline,
    color: GeoTone.neutral,
  ),
  'DISPUTED' => (
    label: switch (disputeState) {
      'NGO_WITHDREW' => 'Disputed · Both report no collection',
      'NGO_MAINTAINS' => 'Disputed · Conflicting reports',
      'NGO_NO_RESPONSE' => 'Disputed · NGO response period ended',
      _ => 'Disputed · Awaiting NGO response',
    },
    icon: Icons.report_problem_outlined,
    color: GeoTone.danger,
  ),
  _ => (
    label: 'Collected',
    icon: Icons.check_circle_outline,
    color: GeoTone.neutral,
  ),
};

/// Exact closing line of every disputed handover card.
const handoverSupportMessage =
    'Please contact the system support for further assistance.';

/// One-line explanation of a dispute outcome. Display only: derived from the
/// existing backend `dispute_state`; no new states.
String handoverDisputeExplanation(HandoverAcknowledgement item) =>
    switch (item.disputeState) {
      'NGO_WITHDREW' =>
        'Both parties reported that the items were not collected.',
      'NGO_MAINTAINS' =>
        'The ${item.counterpartTitle == 'Donor' ? 'donor' : 'Hub Admin'} '
            'reported no handover, but the NGO reported collecting the items.',
      'NGO_NO_RESPONSE' =>
        'The NGO did not respond within the 24-hour response period.',
      _ =>
        'The ${item.counterpartTitle == 'Donor' ? 'donor' : 'Hub Admin'} '
            'reported no handover. The NGO can respond once within 24 hours.',
    };

class HandoverStatusChip extends StatelessWidget {
  const HandoverStatusChip({
    super.key,
    required this.status,
    this.disputeState,
  });
  final String status;
  final String? disputeState;

  @override
  Widget build(BuildContext context) {
    final style = handoverStatusStyle(status, disputeState);
    return Semantics(
      label: 'Handover status: ${style.label}',
      child: ExcludeSemantics(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: style.color.withValues(alpha: .1),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: style.color.withValues(alpha: .4)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(style.icon, size: 16, color: style.color),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  style.label,
                  style: TextStyle(
                    color: style.color,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class HandoverAcknowledgementRepository {
  HandoverAcknowledgementRepository({
    required this.rpc,
    required this.identity,
  });

  factory HandoverAcknowledgementRepository.live() {
    final client = Supabase.instance.client;
    return HandoverAcknowledgementRepository(
      rpc: (name, params) => client.rpc(name, params: params),
      identity: () => client.auth.currentUser?.id,
    );
  }

  final HandoverRpc rpc;
  final String? Function() identity;

  static const listContract = 'geolock.handover-acknowledgements.v1';
  static const ackContract = 'geolock.handover-acknowledgement.v1';
  static const responseContract = 'geolock.handover-dispute-response.v1';

  Future<List<HandoverAcknowledgement>> list(
    HandoverViewer viewer, {
    String? hubId,
    String? subjectId,
  }) async {
    final owner = identity();
    if (owner == null) throw StateError('Sign in again.');
    final value = await rpc('get_my_handover_acknowledgements', {
      'p_role': viewer.role,
      'p_hub': hubId,
      'p_subject': subjectId,
    });
    if (identity() != owner) throw StateError('Account changed. Refresh.');
    if (value is! Map ||
        value['contract'] != listContract ||
        value['rows'] is! List) {
      throw const FormatException('Invalid handover response.');
    }
    return [
      for (final row in value['rows'] as List)
        if (row is Map && row['claim_id'] is String)
          HandoverAcknowledgement(Map<String, dynamic>.from(row)),
    ];
  }

  /// Donor or hub admin: YES / NO (with reason) for one completed claim.
  Future<Map<String, dynamic>> acknowledge(
    String claimId, {
    required bool handedOver,
    String? reason,
  }) => _send(
    'acknowledge_my_handover',
    claimId,
    ackContract,
    {'handed_over': handedOver, 'reason': reason},
    (request) => {
      'p_claim': claimId,
      'p_handed_over': handedOver,
      'p_reason': reason,
      'p_request': request,
    },
  );

  /// NGO: the single response to a dispute.
  Future<Map<String, dynamic>> respond(
    String claimId, {
    required bool collected,
    String? note,
  }) {
    final trimmed = note?.trim();
    final cleanNote = trimmed == null || trimmed.isEmpty ? null : trimmed;
    return _send(
      'respond_to_my_handover_dispute',
      claimId,
      responseContract,
      {'collected': collected, 'note': cleanNote},
      (request) => {
        'p_claim': claimId,
        'p_collected': collected,
        'p_note': cleanNote,
        'p_request': request,
      },
    );
  }

  /// The request ID is saved before sending, so an uncertain outcome (timeout,
  /// lost connection) is retried with the same ID and the database replays its
  /// receipt instead of recording twice.
  Future<Map<String, dynamic>> _send(
    String name,
    String claimId,
    String contract,
    Map<String, dynamic> payload,
    Map<String, dynamic> Function(String request) params,
  ) async {
    final owner = identity();
    if (owner == null) throw StateError('Sign in again.');
    final prefs = await SharedPreferences.getInstance();
    final key = 'handover_${name}_${owner}_$claimId';
    final saved = jsonDecode(prefs.getString(key) ?? '{}');
    final digest = jsonEncode(payload);
    var request = saved is Map && saved['payload'] == digest
        ? saved['request_id'] as String?
        : null;
    if (request == null) {
      request = const Uuid().v4();
      await prefs.setString(
        key,
        jsonEncode({'request_id': request, 'payload': digest}),
      );
    }
    final Object? value;
    try {
      value = await rpc(name, params(request));
    } on PostgrestException catch (error) {
      // A definite refusal recorded nothing: forget the request.
      if (error.code == 'P0001') await prefs.remove(key);
      rethrow;
    }
    if (identity() != owner) throw StateError('Account changed. Refresh.');
    if (value is! Map ||
        value['contract'] != contract ||
        value['claim_id'] != claimId ||
        value['custody_changed'] != false) {
      throw const FormatException('Handover receipt mismatch.');
    }
    await prefs.remove(key);
    return Map<String, dynamic>.from(value);
  }
}

/// Plain-language message for a refusal from the handover RPCs.
String handoverErrorMessage(Object error) {
  final text = error is PostgrestException ? error.message : '$error';
  return switch (text) {
    final t when t.contains('HANDOVER_ACK_WINDOW_CLOSED') =>
      'The 24-hour confirmation window has ended.',
    final t when t.contains('HANDOVER_ACK_ALREADY_RECORDED') =>
      'An answer was already recorded.',
    final t when t.contains('HANDOVER_DISPUTE_WINDOW_CLOSED') =>
      'The 24-hour response window has ended.',
    final t when t.contains('HANDOVER_DISPUTE_ALREADY_ANSWERED') =>
      'You already responded to this dispute.',
    final t when t.contains('FORBIDDEN') =>
      'You cannot answer for this pickup.',
    _ => 'Could not save your answer. Check your connection and try again.',
  };
}

/// Lists the caller's handover confirmations for one donation, claim or hub
/// batch and lets them answer. Shows nothing when there is nothing to show
/// (including older pickups and a backend without this feature).
class HandoverAcknowledgementPanel extends StatefulWidget {
  const HandoverAcknowledgementPanel({
    super.key,
    required this.viewer,
    required this.subjectId,
    this.hubId,
    this.repository,
    this.onChanged,
  });

  final HandoverViewer viewer;
  final String subjectId;
  final String? hubId;
  final HandoverAcknowledgementRepository? repository;
  final VoidCallback? onChanged;

  @override
  State<HandoverAcknowledgementPanel> createState() =>
      _HandoverAcknowledgementPanelState();
}

class _HandoverAcknowledgementPanelState
    extends State<HandoverAcknowledgementPanel> {
  HandoverAcknowledgementRepository? _live;
  late Future<List<HandoverAcknowledgement>> _rows = _load();
  bool _busy = false;
  bool _prompting = false;
  String? _error;

  /// The injected repository, else the live one. Null when no backend is
  /// configured (for example pages pumped in widget tests): nothing is shown.
  HandoverAcknowledgementRepository? get _repo {
    if (widget.repository != null) return widget.repository;
    try {
      return _live ??= HandoverAcknowledgementRepository.live();
    } catch (_) {
      return null;
    }
  }

  @override
  void didUpdateWidget(HandoverAcknowledgementPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.subjectId != widget.subjectId ||
        oldWidget.viewer != widget.viewer ||
        oldWidget.hubId != widget.hubId ||
        oldWidget.repository != widget.repository) {
      _error = null;
      _rows = _load();
    }
  }

  Future<List<HandoverAcknowledgement>> _load() async {
    final repo = _repo;
    if (repo == null) return const [];
    final rows = await repo.list(
      widget.viewer,
      hubId: widget.hubId,
      subjectId: widget.subjectId,
    );
    return rows.where((r) => r.status != 'NOT_REQUESTED').toList();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      widget.onChanged?.call();
    } catch (error) {
      if (mounted) setState(() => _error = handoverErrorMessage(error));
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _rows = _load();
      });
    }
  }

  Future<void> _answer(HandoverAcknowledgement item, bool yes) async {
    if (_busy || _prompting) return;
    setState(() => _prompting = true);
    try {
      await _answerPrompted(item, yes);
    } finally {
      if (mounted) setState(() => _prompting = false);
    }
  }

  Future<void> _answerPrompted(HandoverAcknowledgement item, bool yes) async {
    String? reason;
    if (!yes) {
      reason = await showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (_) => _ReasonSheet(item: item),
      );
      if (reason == null) return;
    } else {
      final ok = await _confirm(
        'Confirm handover of ${item.reference}?',
        'This records that you handed the items to ${item.ngoName}. '
            'Your answer is final.',
        'Yes, handed over',
      );
      if (!ok) return;
    }
    if (!mounted) return;
    await _run(
      () => _repo!.acknowledge(item.claimId, handedOver: yes, reason: reason),
    );
  }

  Future<void> _respond(HandoverAcknowledgement item, bool collected) async {
    if (_busy || _prompting) return;
    setState(() => _prompting = true);
    final String? note;
    try {
      // The dialog owns its TextEditingController and disposes it in its own
      // State.dispose, i.e. only after the route (and its exit animation) is
      // gone. null = cancelled; '' = sent without a note.
      note = await showDialog<String>(
        context: context,
        builder: (_) => _DisputeResponseDialog(collected: collected),
      );
    } finally {
      if (mounted) setState(() => _prompting = false);
    }
    if (note == null || !mounted) return;
    await _run(
      () => _repo!.respond(item.claimId, collected: collected, note: note),
    );
  }

  Future<bool> _confirm(String title, String body, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ==
      true;

  @override
  Widget build(BuildContext context) =>
      FutureBuilder<List<HandoverAcknowledgement>>(
        future: _rows,
        builder: (context, snap) {
          // Older backends (no RPC) and read failures simply show nothing;
          // completion records are unaffected either way.
          if (snap.hasError || !snap.hasData || snap.data!.isEmpty) {
            return const SizedBox.shrink();
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final item in snap.data!)
                _HandoverCard(
                  key: ValueKey('handover-${item.claimId}'),
                  item: item,
                  viewer: widget.viewer,
                  busy: _busy || _prompting,
                  onAnswer: (yes) => _answer(item, yes),
                  onRespond: (collected) => _respond(item, collected),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    _error!,
                    key: const Key('handover-error'),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
            ],
          );
        },
      );
}

class _HandoverCard extends StatelessWidget {
  const _HandoverCard({
    super.key,
    required this.item,
    required this.viewer,
    required this.busy,
    required this.onAnswer,
    required this.onRespond,
  });

  final HandoverAcknowledgement item;
  final HandoverViewer viewer;
  final bool busy;
  final ValueChanged<bool> onAnswer;
  final ValueChanged<bool> onRespond;

  /// Non-disputed states only; disputes use [_DisputedHandoverCard].
  List<String> _lines() {
    final completed = item.time('completed_at');
    final deadline = item.time('deadline');
    final answered = item.time('acknowledged_at');
    final ngo = viewer == HandoverViewer.ngo;
    final who = ngo ? 'The ${item.counterpart}' : 'You';
    return [
      if (ngo)
        'You recorded ${item.reference} as collected${completed == null ? '' : ' on $completed'}.'
      else
        '${item.ngoName} reported collecting ${item.reference}${completed == null ? '' : ' on $completed'}.',
      switch (item.status) {
        'AWAITING_CONFIRMATION' =>
          ngo
              ? 'Waiting for the ${item.counterpart} to confirm${deadline == null ? '' : ' (until $deadline)'}.'
              : 'Please answer${deadline == null ? '' : ' by $deadline'}.',
        'CONFIRMED' =>
          '$who confirmed the handover${answered == null ? '' : ' on $answered'}.',
        'RECONCILED_CONFIRMED' =>
          'The handover was confirmed by both sides during review.',
        'UNACKNOWLEDGED' =>
          'No answer was recorded within 24 hours. This is not a confirmation.',
        _ => '',
      },
    ].where((line) => line.isNotEmpty).toList();
  }

  @override
  Widget build(BuildContext context) {
    final ask = viewer != HandoverViewer.ngo && item.canAcknowledge;
    final respond = viewer == HandoverViewer.ngo && item.canRespond;
    final title = ask
        ? 'Did you hand over ${item.reference}?'
        : 'Handover · ${item.reference}';
    if (item.status == 'DISPUTED') {
      return _DisputedHandoverCard(
        item: item,
        viewer: viewer,
        title: title,
        respond: respond,
        busy: busy,
        onRespond: onRespond,
      );
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              header: true,
              child: Text(
                title,
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
              ),
            ),
            const SizedBox(height: 6),
            HandoverStatusChip(
              status: item.status,
              disputeState: item.disputeState,
            ),
            const SizedBox(height: 8),
            Text(
              item.title,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            for (final line in _lines())
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(line),
              ),
            if (ask || respond) ...[
              const SizedBox(height: 12),
              _AnswerButtons(
                busy: busy,
                yesKey: Key(
                  ask
                      ? 'handover-yes-${item.claimId}'
                      : 'handover-collected-${item.claimId}',
                ),
                noKey: Key(
                  ask
                      ? 'handover-no-${item.claimId}'
                      : 'handover-not-collected-${item.claimId}',
                ),
                yesLabel: ask ? 'Yes, handed over' : 'I collected the items',
                noLabel: ask ? 'No, not handed over' : 'I did not collect them',
                onYes: () => ask ? onAnswer(true) : onRespond(true),
                onNo: () => ask ? onAnswer(false) : onRespond(false),
              ),
              const SizedBox(height: 6),
              Text(
                ask
                    ? 'Your answer is final. It does not change any stock records.'
                    : 'You can respond once. Stock records are not changed.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Disputed handover: title, outcome, the two statements, next action and the
/// support line, in that order. Same layout for the NGO, donor and Hub Admin;
/// only the "(you)" marker and the NGO's response buttons differ.
class _DisputedHandoverCard extends StatelessWidget {
  const _DisputedHandoverCard({
    required this.item,
    required this.viewer,
    required this.title,
    required this.respond,
    required this.busy,
    required this.onRespond,
  });

  final HandoverAcknowledgement item;
  final HandoverViewer viewer;
  final String title;
  final bool respond;
  final bool busy;
  final ValueChanged<bool> onRespond;

  @override
  Widget build(BuildContext context) {
    final r = item.row;
    final ngo = viewer == HandoverViewer.ngo;
    final counterpartIsViewer =
        viewer == (item.isHub ? HandoverViewer.hubAdmin : HandoverViewer.donor);
    final reported = item.time('acknowledged_at');
    final responded = item.time('ngo_responded_at');
    final due = item.time('response_deadline');
    final completed = item.time('completed_at');
    final note = r['ngo_note'] is String && '${r['ngo_note']}'.trim().isNotEmpty
        ? '${r['ngo_note']}'.trim()
        : null;
    final subject = item.isHub ? 'this batch' : 'this donation';
    final textTheme = Theme.of(context).textTheme;
    final ngoLines = switch (item.disputeState) {
      'NGO_MAINTAINS' => [
        'Collected the items',
        if (responded != null) 'Responded $responded',
      ],
      'NGO_WITHDREW' => [
        'Did not collect the items',
        if (responded != null) 'Responded $responded',
      ],
      'NGO_NO_RESPONSE' => [
        'No response',
        'Response period ended${due == null ? '' : ' $due'}',
      ],
      _ => ['Awaiting response${due == null ? '' : ' · due $due'}'],
    };
    final nextAction = switch (item.disputeState) {
      'AWAITING_NGO' when respond =>
        'Respond once${due == null ? '' : ' by $due'}. Your response is final.',
      'AWAITING_NGO' =>
        (ngo
                ? 'Waiting for your response'
                : 'Waiting for ${item.ngoName} to respond') +
            (due == null ? '.' : ' until $due.'),
      'NGO_NO_RESPONSE' =>
        'The NGO response period has ended. No further response can be '
            'recorded.',
      _ => 'No further action is available in the app.',
    };
    return Card(
      key: ValueKey('handover-dispute-${item.claimId}'),
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              header: true,
              child: Text(
                title,
                style: textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            const SizedBox(height: 2),
            Text(
              completed == null
                  ? item.title
                  : '${item.title} · pickup completed $completed',
              style: textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            HandoverStatusChip(
              status: item.status,
              disputeState: item.disputeState,
            ),
            const SizedBox(height: 6),
            Text(
              handoverDisputeExplanation(item),
              key: ValueKey('handover-dispute-explanation-${item.claimId}'),
            ),
            const Divider(height: 24),
            _StatementSection(
              key: ValueKey('handover-counterpart-${item.claimId}'),
              heading:
                  '${item.counterpartTitle} response'
                  '${counterpartIsViewer ? ' (you)' : ''}',
              lines: [
                'Not handed over · ${handoverReasonLabel(r['reason'])}',
                if (reported != null) 'Reported $reported',
              ],
            ),
            const SizedBox(height: 12),
            _StatementSection(
              key: ValueKey('handover-ngo-${item.claimId}'),
              heading: ngo
                  ? 'NGO response (you)'
                  : 'NGO response · ${item.ngoName}',
              lines: ngoLines,
              note: note,
            ),
            const SizedBox(height: 12),
            _StatementSection(
              key: ValueKey('handover-next-${item.claimId}'),
              heading: 'Next action',
              lines: [
                nextAction,
                'A dispute does not change the collection or inventory '
                    'status of $subject.',
              ],
            ),
            if (respond) ...[
              const SizedBox(height: 12),
              _AnswerButtons(
                busy: busy,
                yesKey: Key('handover-collected-${item.claimId}'),
                noKey: Key('handover-not-collected-${item.claimId}'),
                yesLabel: 'I collected the items',
                noLabel: 'I did not collect them',
                onYes: () => onRespond(true),
                onNo: () => onRespond(false),
              ),
            ],
            const SizedBox(height: 12),
            _SupportNotice(key: ValueKey('handover-support-${item.claimId}')),
          ],
        ),
      ),
    );
  }
}

/// A labelled block of short facts (one statement, or the next action).
class _StatementSection extends StatelessWidget {
  const _StatementSection({
    super.key,
    required this.heading,
    required this.lines,
    this.note,
  });

  final String heading;
  final List<String> lines;
  final String? note;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          heading,
          style: theme.textTheme.labelLarge?.copyWith(
            fontWeight: FontWeight.w700,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        for (final line in lines)
          Padding(padding: const EdgeInsets.only(top: 2), child: Text(line)),
        if (note != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(color: theme.colorScheme.outline, width: 3),
                ),
              ),
              child: Text(
                'Note: $note',
                style: const TextStyle(fontStyle: FontStyle.italic),
              ),
            ),
          ),
      ],
    );
  }
}

/// The support line, set apart from the statements. Text only: there is no
/// in-app support channel to link to.
class _SupportNotice extends StatelessWidget {
  const _SupportNotice({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.support_agent_outlined, size: 20, color: scheme.primary),
          const SizedBox(width: 8),
          const Expanded(child: Text(handoverSupportMessage)),
        ],
      ),
    );
  }
}

/// Side by side on wide screens; stacked full width on narrow phones (320 px)
/// and large text, so labels are never clipped.
class _AnswerButtons extends StatelessWidget {
  const _AnswerButtons({
    required this.busy,
    required this.yesKey,
    required this.noKey,
    required this.yesLabel,
    required this.noLabel,
    required this.onYes,
    required this.onNo,
  });

  final bool busy;
  final Key yesKey, noKey;
  final String yesLabel, noLabel;
  final VoidCallback onYes, onNo;

  @override
  Widget build(BuildContext context) {
    final yes = FilledButton(
      key: yesKey,
      onPressed: busy ? null : onYes,
      style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
      child: Text(yesLabel, textAlign: TextAlign.center),
    );
    final no = OutlinedButton(
      key: noKey,
      onPressed: busy ? null : onNo,
      style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
      child: Text(noLabel, textAlign: TextAlign.center),
    );
    return LayoutBuilder(
      builder: (context, box) {
        final narrow =
            box.maxWidth < 360 ||
            MediaQuery.textScalerOf(context).scale(1) > 1.3;
        if (narrow) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [yes, const SizedBox(height: 8), no],
          );
        }
        return Row(
          children: [
            Expanded(child: yes),
            const SizedBox(width: 8),
            Expanded(child: no),
          ],
        );
      },
    );
  }
}

/// The NGO's response dialog. It owns the note controller, so the controller
/// lives exactly as long as the TextField (including the exit animation), and
/// it pops at most once.
class _DisputeResponseDialog extends StatefulWidget {
  const _DisputeResponseDialog({required this.collected});
  final bool collected;
  @override
  State<_DisputeResponseDialog> createState() => _DisputeResponseDialogState();
}

class _DisputeResponseDialogState extends State<_DisputeResponseDialog> {
  final _note = TextEditingController();
  bool _closed = false;

  void _close(String? result) {
    if (_closed) return;
    _closed = true;
    Navigator.of(context).pop(result);
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      widget.collected
          ? 'I collected the items'
          : 'I did not collect the items',
    ),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Your response is final. It does not change any stock '
            'records; both statements stay on record.',
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('handover-response-note'),
            controller: _note,
            maxLength: 280,
            maxLines: 3,
            decoration: const InputDecoration(
              labelText: 'Note (optional)',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => _close(null), child: const Text('Cancel')),
      FilledButton(
        key: const Key('handover-send-response'),
        onPressed: () => _close(_note.text),
        child: const Text('Send response'),
      ),
    ],
  );
}

class _ReasonSheet extends StatefulWidget {
  const _ReasonSheet({required this.item});
  final HandoverAcknowledgement item;
  @override
  State<_ReasonSheet> createState() => _ReasonSheetState();
}

class _ReasonSheetState extends State<_ReasonSheet> {
  String? _reason;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${widget.item.reference} was not handed over',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(
            'This records a dispute and notifies ${widget.item.ngoName}. '
            'Your answer is final. The original collection and stock records '
            'stay unchanged and nothing is listed again automatically.',
            key: const Key('handover-dispute-explanation'),
          ),
          const SizedBox(height: 8),
          for (final entry in handoverDisputeReasons.entries)
            ListTile(
              key: Key('handover-reason-${entry.key}'),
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
            key: const Key('handover-submit-dispute'),
            onPressed: _reason == null
                ? null
                : () => Navigator.of(context).pop(_reason),
            child: const Text('Record dispute'),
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
