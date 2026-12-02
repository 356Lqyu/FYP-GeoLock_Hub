import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:uuid/uuid.dart';
import '../handover/handover_acknowledgement.dart';
import '../routing/claim_coordination.dart';
import '../routing/reconciliation_status.dart';
import '../routing/unsuccessful_pickup.dart';
import 'hub_admin_controller.dart';
import 'hub_donation_detail_page.dart';
import 'hub_service.dart';
import 'hub_widgets.dart';

enum _ListingFilter { open, waiting, claimed, done, all }

class HubListingPage extends StatefulWidget {
  final HubAdminController controller;
  const HubListingPage({super.key, required this.controller});

  @override
  State<HubListingPage> createState() => _HubListingPageState();
}

class _HubListingPageState extends State<HubListingPage>
    with HubReloadOnChange {
  late Future<List<HubBatchListing>> _rows;
  _ListingFilter _filter = _ListingFilter.open;

  HubAdminController get _c => widget.controller;

  @override
  void initState() {
    super.initState();
    hubNeedsReload(_c);
    _rows = HubService.listings(_c.hubId);
    _c.addListener(_onControllerChanged);
  }

  @override
  void dispose() {
    _c.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (hubNeedsReload(_c) && mounted) {
      final rows = HubService.listings(_c.hubId);
      setState(() {
        _rows = rows;
      });
    }
  }

  Future<void> _refresh() async {
    final rows = HubService.listings(_c.hubId);
    setState(() {
      _rows = rows;
    });
    await _rows;
  }

  static bool _keep(HubBatchListing r, _ListingFilter f) => switch (f) {
    _ListingFilter.open => r.isOpen,
    _ListingFilter.waiting => r.stage == HubListingStage.waitingForNgo,
    _ListingFilter.claimed =>
      r.stage == HubListingStage.claimed ||
          r.stage == HubListingStage.pickupInProgress ||
          r.stage == HubListingStage.handoverReview,
    _ListingFilter.done => !r.isOpen,
    _ListingFilter.all => true,
  };

  Future<void> _open(HubBatchListing r) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => HubListingDetailPage(
          controller: _c,
          batchId: r.batchId,
          hubName: _c.hub.name,
        ),
      ),
    );
    if (mounted) await _refresh();
  }

  @override
  Widget build(BuildContext context) => HubRefreshList<List<HubBatchListing>>(
    future: _rows,
    onRefresh: _refresh,
    builder: (context, rows) {
      const labels = {
        _ListingFilter.open: 'Active',
        _ListingFilter.waiting: 'Waiting',
        _ListingFilter.claimed: 'Claimed',
        _ListingFilter.done: 'Done',
        _ListingFilter.all: 'All',
      };
      final chips = {
        for (final f in _ListingFilter.values)
          f: rows.where((r) => _keep(r, f)).length,
      };
      final shown = rows.where((r) => _keep(r, _filter)).toList();
      return [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final f in _ListingFilter.values)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text('${labels[f]} (${chips[f]})'),
                    selected: _filter == f,
                    onSelected: (_) => setState(() => _filter = f),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        if (shown.isEmpty)
          HubEmptyState(
            icon: Icons.campaign_outlined,
            title: rows.isEmpty ? 'No batch listings yet' : 'Nothing here',
            message: rows.isEmpty
                ? 'Build a batch from stored donations to list it for NGOs.'
                : 'Try another filter.',
            actionLabel: rows.isEmpty ? 'Go to inventory' : null,
            onAction: rows.isEmpty
                ? () => _c.openTab(HubAdminTab.inventory)
                : null,
          ),
        for (final r in shown) _ListingCard(row: r, onTap: () => _open(r)),
      ];
    },
  );
}

class _ListingCard extends StatelessWidget {
  final HubBatchListing row;
  final VoidCallback onTap;
  const _ListingCard({required this.row, required this.onTap});

  @override
  Widget build(BuildContext context) => HubCard(
    onTap: onTap,
    borderColor: row.stage == HubListingStage.handoverReview
        ? HubColors.amber.withValues(alpha: .6)
        : null,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            HubPhoto(
              row.coverPath,
              size: 60,
              placeholderIcon: Icons.all_inbox_outlined,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${row.categoryName} batch',
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 15,
                    ),
                  ),
                  Text(
                    '${row.donationCount} donations · ${hubKg(row.weightKg)}',
                    style: const TextStyle(color: HubColors.muted),
                  ),
                  Text(
                    row.ngoName != null
                        ? 'NGO: ${row.ngoName}'
                        : 'Listed ${hubAgo(row.publishedAt)}',
                    style: const TextStyle(color: HubColors.muted),
                  ),
                ],
              ),
            ),
            HubStatusChip(
              hubStageLabel(row.stage),
              color: hubStageColor(row.stage),
              icon: hubStageIcon(row.stage),
            ),
          ],
        ),
        if (row.stage != HubListingStage.cancelled) ...[
          const SizedBox(height: 12),
          HubPickupProgress(stage: row.stage),
        ],
      ],
    ),
  );
}

/// Four-step bar: Listed -> Claimed -> On the way -> Collected.
class HubPickupProgress extends StatelessWidget {
  final HubListingStage stage;
  const HubPickupProgress({super.key, required this.stage});

  int get _reached => switch (stage) {
    HubListingStage.waitingForNgo => 0,
    HubListingStage.claimed => 1,
    HubListingStage.pickupInProgress => 2,
    HubListingStage.handoverReview => 2,
    HubListingStage.collected => 3,
    HubListingStage.cancelled => -1,
  };

  @override
  Widget build(BuildContext context) {
    const steps = ['Listed', 'Claimed', 'On the way', 'Collected'];
    final reached = _reached;
    return Row(
      children: [
        for (var i = 0; i < steps.length; i++) ...[
          Expanded(
            child: Column(
              children: [
                Container(
                  height: 6,
                  decoration: BoxDecoration(
                    color: i <= reached ? HubColors.green : HubColors.softGreen,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  steps[i],
                  style: TextStyle(
                    fontSize: 11,
                    color: i <= reached ? HubColors.ink : HubColors.muted,
                    fontWeight: i == reached
                        ? FontWeight.w800
                        : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          if (i < steps.length - 1) const SizedBox(width: 4),
        ],
      ],
    );
  }
}

// Detail of one batch listing.

class HubListingDetailPage extends StatefulWidget {
  final HubAdminController controller;
  final String batchId;
  final String hubName;

  /// Post-completion handover confirmation reads/answers; live by default.
  final HandoverAcknowledgementRepository? handoverRepository;

  const HubListingDetailPage({
    super.key,
    required this.controller,
    required this.batchId,
    required this.hubName,
    this.handoverRepository,
  });

  @override
  State<HubListingDetailPage> createState() => _HubListingDetailPageState();
}

typedef _ListingData = ({
  HubBatchListing? listing,
  Map<String, dynamic> detail,
  Map<String, dynamic>? coordination,
  bool pending,
});

class _HubListingDetailPageState extends State<HubListingDetailPage> {
  static const _statementRpc = 'submit_claim_reconciliation_v2';
  late final _coordination = ClaimCoordinationRepository.live();
  late final _owner = _coordination.identity();
  late final _hub = widget.controller.hubId;
  late Future<_ListingData> _data = _load();
  bool _busy = false;

  bool get _isCurrent =>
      mounted &&
      _owner != null &&
      _coordination.identity() == _owner &&
      widget.controller.hubId == _hub;

  Future<Map<String, dynamic>> _readCase(HubBatchListing listing) async {
    final row = await _coordination.read(listing.claimId!);
    final statements = row['statements'];
    if (listing.caseId == null ||
        row['case_id'] != listing.caseId ||
        row['evidence_round'] is! int ||
        row['evidence_version'] is! int ||
        statements is! List ||
        statements.any(
          (value) =>
              value is! Map ||
              value['round'] is! int ||
              !const {'NGO', 'Source'}.contains(value['participant']) ||
              value['handover_confirmed'] is! bool,
        )) {
      throw const FormatException('Invalid handover case association.');
    }
    return row;
  }

  Future<_ListingData> _load({String? rejectedRequestId}) async {
    if (!_isCurrent) throw StateError('Hub account changed.');
    final results = await Future.wait([
      HubService.listings(_hub),
      HubService.batchDetail(_hub, widget.batchId),
    ]);
    if (!_isCurrent) throw StateError('Hub account changed.');
    final listings = results[0] as List<HubBatchListing>;
    final listing = listings
        .where((l) => l.batchId == widget.batchId)
        .firstOrNull;
    final claim = listing?.claimId;
    Map<String, dynamic>? row;
    var pending = false;
    var recovered = false;
    if (claim != null && listing != null && listing.caseStatus != null) {
      try {
        row = await _readCase(listing);
        if (_isCurrent && await _coordination.pending(claim) != null) {
          pending = true;
          if (_isCurrent &&
              !await _coordination.checkSavedSourceStatement(
                claim,
                row,
                rejectedRequestId: rejectedRequestId,
              )) {
            // A receipt may have committed after the first case read.
            row = await _readCase(listing);
            pending = false;
            recovered = rejectedRequestId == null;
          }
        }
      } catch (_) {
        // Keep the listing available and fail closed on statement actions.
        row = null;
      }
    }
    if (!_isCurrent) throw StateError('Hub account changed.');
    if (recovered) widget.controller.dataChanged();
    return (
      listing: listing,
      detail: results[1] as Map<String, dynamic>,
      coordination: row,
      pending: pending,
    );
  }

  Future<_ListingData?> _refreshListing({String? rejectedRequestId}) async {
    if (!_isCurrent) return null;
    final data = _load(rejectedRequestId: rejectedRequestId);
    setState(() {
      _data = data;
    });
    try {
      return await data;
    } catch (_) {
      // HubRefreshList renders the failed read and its retry action.
      return null;
    }
  }

  Future<void> _refresh() async {
    if (!_busy) await _refreshListing();
  }

  void _showHandoverMessage(String message) {
    if (_isCurrent) hubToast(context, message);
  }

  bool _canSubmit(Map<String, dynamic> row) =>
      row['can_submit'] == true &&
      const {'OPEN', 'MANUAL_REVIEW'}.contains(row['case_status']) &&
      coordinationStatement(row, 'Source', row['evidence_round'] as int) ==
          null;

  Future<void> _answerHandover(
    HubBatchListing listing,
    Map<String, dynamic> row,
    bool collected,
  ) async {
    if (_busy || !_isCurrent || !_canSubmit(row)) return;
    setState(() => _busy = true);
    try {
      final ok = await hubConfirm(
        context,
        title: collected ? 'NGO collected the batch?' : 'Batch not collected?',
        message: collected
            ? 'Confirm that ${listing.ngoName ?? 'the NGO'} took all '
                  '${listing.donationCount} donations from the hub.'
            : 'Confirm that the batch is still at the hub. '
                  'The NGO submits a separate answer.',
        confirmLabel: collected ? 'Yes, collected' : 'Not collected',
        destructive: !collected,
      );
      if (!ok || !_isCurrent) return;
      final claim = listing.claimId!;
      final Map<String, dynamic> fresh;
      try {
        fresh = await _readCase(listing);
      } catch (_) {
        await _refreshListing();
        _showHandoverMessage(
          'Could not verify handover status. No answer was sent.',
        );
        return;
      }
      if (!_isCurrent) return;
      if (fresh['case_id'] != row['case_id'] ||
          fresh['evidence_round'] != row['evidence_round'] ||
          fresh['evidence_version'] != row['evidence_version'] ||
          !_canSubmit(fresh)) {
        await _refreshListing();
        _showHandoverMessage('Handover status changed. Check the latest case.');
        return;
      }

      final request = const Uuid().v4();
      try {
        await _coordination.send(claim, _statementRpc, {
          'p_claim': claim,
          'p_handover_confirmed': collected,
          'p_expected_round': fresh['evidence_round'],
          'p_expected_version': fresh['evidence_version'],
        }, freshRequestId: request);
      } catch (error) {
        final duplicateStatement =
            error is PostgrestException &&
            error.code == '23505' &&
            error.message.contains(
              'claim_reconciliation_one_response_per_round',
            );
        final definiteRejection =
            error is PostgrestException &&
            const {'P0001', 'P0002', '42501', '23505'}.contains(error.code) &&
            !duplicateStatement;
        final updated = await _refreshListing(
          rejectedRequestId: definiteRejection ? request : null,
        );
        if (!_isCurrent) return;
        final confirmed = updated?.coordination;
        final statementExists =
            confirmed != null &&
            coordinationStatement(
                  confirmed,
                  'Source',
                  fresh['evidence_round'] as int,
                ) !=
                null;
        if (statementExists) return;
        if (definiteRejection &&
            updated != null &&
            confirmed != null &&
            !updated.pending) {
          _showHandoverMessage(
            'The answer was rejected. Check the latest handover status.',
          );
        } else {
          _showHandoverMessage(
            'Answer not yet confirmed. Check the saved outcome before trying again.',
          );
        }
        return;
      }
      if (!_isCurrent) return;
      widget.controller.dataChanged();
      final refreshed = await _refreshListing();
      _showHandoverMessage(
        refreshed?.coordination != null
            ? 'Thank you. Your answer was saved.'
            : 'Your answer was saved. The handover status could not refresh.',
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Batch listing')),
    body: HubRefreshList<_ListingData>(
      future: _data,
      onRefresh: _refresh,
      builder: (context, data) {
        final (:listing, :detail, :coordination, :pending) = data;
        final donations = (detail['donations'] as List? ?? const [])
            .whereType<Map>()
            .map((d) => Map<String, dynamic>.from(d))
            .toList();
        final cover = hubText(detail['batch_cover_path']);
        return [
          ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: LayoutBuilder(
                builder: (context, box) => HubPhoto(
                  cover,
                  size: box.maxWidth,
                  placeholderIcon: Icons.all_inbox_outlined,
                ),
              ),
            ),
          ),
          if (listing != null) ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${listing.categoryName} batch',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                HubStatusChip(
                  hubStageLabel(listing.stage),
                  color: hubStageColor(listing.stage),
                  icon: hubStageIcon(listing.stage),
                ),
              ],
            ),
            Text(
              '${listing.donationCount} donations · ${hubKg(listing.weightKg)} · '
              'from ${widget.hubName}',
              style: const TextStyle(color: HubColors.muted),
            ),
            const SizedBox(height: 12),
            if (listing.claimId != null && listing.caseStatus != null)
              _handoverCard(listing, coordination, pending),
            HandoverAcknowledgementPanel(
              viewer: HandoverViewer.hubAdmin,
              hubId: _hub,
              subjectId: widget.batchId,
              repository: widget.handoverRepository,
            ),
            HubCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Pickup progress',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 10),
                  if (listing.stage != HubListingStage.cancelled)
                    HubPickupProgress(stage: listing.stage),
                  const SizedBox(height: 10),
                  HubInfoRow(
                    Icons.campaign_outlined,
                    'Listed',
                    hubDateTime(listing.publishedAt),
                  ),
                  if (listing.claimedAt != null)
                    HubInfoRow(
                      Icons.assignment_turned_in_outlined,
                      'Claimed',
                      hubDateTime(listing.claimedAt),
                    ),
                  if (listing.collectedAt != null)
                    HubInfoRow(
                      Icons.task_alt,
                      'Collected',
                      hubDateTime(listing.collectedAt),
                    ),
                  if (listing.endedClaimCount > 0)
                    HubInfoRow(
                      Icons.undo,
                      'Earlier claims',
                      '${listing.endedClaimCount} ended without pickup',
                    ),
                ],
              ),
            ),
            if (listing.ngoName != null)
              HubCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Collecting NGO',
                      style: TextStyle(fontWeight: FontWeight.w800),
                    ),
                    const SizedBox(height: 6),
                    HubInfoRow(Icons.groups_outlined, 'NGO', listing.ngoName!),
                    if (listing.ngoPhone != null)
                      HubInfoRow(
                        Icons.phone_outlined,
                        'Phone',
                        listing.ngoPhone!,
                      ),
                    if (listing.claimStatus == 'ACTIVE' &&
                        listing.leaseExpiresAt != null)
                      HubInfoRow(
                        Icons.timer_outlined,
                        'Pickup by',
                        '${hubDateTime(listing.leaseExpiresAt)} '
                            '(claim is released after that)',
                      ),
                    if (listing.claimStatus == 'ACTIVE')
                      const Padding(
                        padding: EdgeInsets.only(top: 6),
                        child: Text(
                          'Hand over all donations in this batch when the NGO arrives. '
                          'The NGO confirms the pickup in their app.',
                          style: TextStyle(color: HubColors.muted),
                        ),
                      ),
                  ],
                ),
              ),
          ],
          HubSectionTitle('Donations in this batch (${donations.length})'),
          for (final d in donations)
            HubCard(
              padding: const EdgeInsets.all(10),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => HubDonationDetailPage(
                    controller: widget.controller,
                    donationId: d['donation_id'].toString(),
                  ),
                ),
              ),
              child: Row(
                children: [
                  HubPhoto(hubText(d['primary_image_path']), size: 44),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      d['title']?.toString() ?? 'Donation',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                  Text(hubKg(hubDouble(d['weight_kg']))),
                  const Icon(Icons.chevron_right, color: HubColors.muted),
                ],
              ),
            ),
        ];
      },
    ),
  );

  Widget _handoverCard(
    HubBatchListing listing,
    Map<String, dynamic>? row,
    bool pending,
  ) {
    final summary = row == null
        ? null
        : reconciliationSummary(
            row,
            viewerRole: 'HUB_ADMIN',
            sourceType: 'HUB_BATCH',
          );
    final round = row?['evidence_round'];
    final answer = row != null && round is int
        ? coordinationStatement(row, 'Source', round)
        : null;
    final canSubmit = row != null && !pending && _canSubmit(row);
    final reportLine = row == null ? null : unsuccessfulPickupReportLine(row);
    if (!canSubmit) {
      final title = summary?.resolved == true
          ? summary!.status
          : answer != null
          ? 'Handover response submitted'
          : pending
          ? 'Answer not yet confirmed.'
          : 'Handover status';
      final message = switch ((row, summary)) {
        (null, _) => 'Handover status is unavailable. Check the case again.',
        (final data?, final status?) when status.resolved =>
          claimCoordinationMessage(data),
        (_, _) when pending =>
          'Check the saved outcome. Your answer will not be resent.',
        (final data?, final status?)
            when status.counterpartResponded == false &&
                answer != null &&
                data['blocker'] == 'AWAITING_COUNTERPART' =>
          "Waiting for the NGO's response.",
        (final data?, _) when data['blocker'] == 'AWAITING_COUNTERPART' =>
          'No response action is available for this round.',
        (final data?, _) => claimCoordinationMessage(data),
      };
      return HubCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.w800)),
            if (answer != null && summary?.resolved != true)
              Text(
                answer
                    ? 'Your answer: Yes, collected'
                    : 'Your answer: Not collected',
              ),
            Text(message),
            if (row == null || pending)
              TextButton(
                onPressed: _busy ? null : _refresh,
                child: const Text('Check answer'),
              ),
          ],
        ),
      );
    }
    return HubCard(
      color: const Color(0xfffff8e8),
      borderColor: HubColors.amber.withValues(alpha: .5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.help_outline, color: HubColors.amber),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Did the NGO collect this batch?',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            reportLine != null
                ? '$reportLine Confirm whether the batch is still at the hub. '
                      'Your answer and the NGO\'s answer decide what happens '
                      'to the donations.'
                : 'The pickup was not confirmed before the claim expired. Your answer and the '
                      'NGO\'s answer decide what happens to the donations.',
            key: const Key('hub-handover-question'),
          ),
          if (summary?.counterpartResponded == true)
            const Text('The NGO has submitted a statement.'),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () => _answerHandover(listing, row, false),
                  child: const Text('Not collected'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton(
                  onPressed: _busy
                      ? null
                      : () => _answerHandover(listing, row, true),
                  child: const Text('Yes, collected'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
