import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show DateFormat, NumberFormat;

import '../../l10n/app_localizations.dart';
import '../models/mission_analytics.dart';
import '../models/analytics_sample.dart';
import '../models/session.dart';
import '../models/mission_control.dart';
import '../theme/app_theme.dart';
import '../widgets/hermes_app_bar.dart';

part 'analytics_panels.dart';

/// Local view of the existing Mission Control session snapshot.
class MissionAnalyticsScreen extends StatefulWidget {
  const MissionAnalyticsScreen({
    super.key,
    this.history,
    required this.instanceLabel,
    required this.workspaceLabel,
    required this.workspaceProfiles,
    required this.scopeChanged,
    required this.loading,
    required this.stale,
    required this.unsupported,
    required this.loadedAt,
    required this.sessions,
  });

  final AnalyticsGet? history;
  final String instanceLabel;
  final String? workspaceLabel;
  final Set<String>? workspaceProfiles;
  final bool scopeChanged;
  final bool loading;
  final bool stale;
  final bool unsupported;
  final DateTime? loadedAt;
  final List<Session> sessions;

  @override
  State<MissionAnalyticsScreen> createState() => _MissionAnalyticsScreenState();
}

class _MissionAnalyticsScreenState extends State<MissionAnalyticsScreen> {
  AnalyticsSample? _sample;
  int _generation = 0;
  bool _loadingSample = false;
  void _clearSample() {
    _generation++;
    _sample = null;
    _loadingSample = false;
  }

  @override
  void didUpdateWidget(covariant MissionAnalyticsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.scopeChanged ||
        widget.stale ||
        widget.loadedAt != oldWidget.loadedAt ||
        widget.sessions != oldWidget.sessions ||
        widget.workspaceProfiles != oldWidget.workspaceProfiles ||
        widget.history == null) {
      _clearSample();
    }
  }

  Future<void> _analyze(MissionAnalytics usage) async {
    final get = widget.history;
    if (get == null ||
        _loadingSample ||
        widget.stale ||
        widget.scopeChanged ||
        widget.loadedAt == null) {
      return;
    }
    final epoch = ++_generation;
    bool valid() =>
        mounted &&
        epoch == _generation &&
        !widget.scopeChanged &&
        !widget.stale &&
        ModalRoute.of(context)?.isCurrent == true;
    setState(() => _loadingSample = true);
    try {
      final data = await AnalyticsSample.load(
        usage.rows,
        widget.loadedAt!,
        get,
        valid,
      );
      if (valid()) _sample = data;
    } finally {
      if (mounted && epoch == _generation) {
        setState(() => _loadingSample = false);
      }
    }
  }

  String _panel = 'Overview';
  var _range = MissionAnalyticsRange.all;

  @override
  Widget build(BuildContext context) {
    final strings = Strings.of(context);
    final theme = Theme.of(context);
    final number = NumberFormat.decimalPattern(strings.localeName);
    final loadedAt = widget.loadedAt;
    final usage = loadedAt == null
        ? null
        : MissionAnalytics.fromSessions(
            widget.sessions,
            range: _range,
            loadedAt: loadedAt,
            workspaceProfiles: widget.workspaceProfiles,
          );
    final date = DateFormat.yMMMd(strings.localeName);
    return Scaffold(
      appBar: HermesAppBar(title: Text(strings.missionAnalyticsTitle)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(widget.instanceLabel, style: theme.textTheme.titleLarge),
            if (widget.workspaceLabel case final workspace?) Text(workspace),
            const SizedBox(height: 8),
            Text(
              'Loaded sessions only · Data may be incomplete',
              style: theme.textTheme.bodySmall,
            ),
            if (widget.loading) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
            const SizedBox(height: 16),
            if (widget.stale) Text(strings.missionAnalyticsStale),
            if (widget.scopeChanged)
              Text(strings.missionAnalyticsScopeChanged)
            else if (loadedAt == null || usage == null) ...[
              if (!widget.loading)
                Text(
                  widget.unsupported
                      ? strings.missionAnalyticsUnsupported
                      : strings.missionAnalyticsUnavailable,
                ),
            ] else ...[
              Text(
                strings.missionAnalyticsSnapshot(
                  date.add_jm().format(loadedAt.toLocal()),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final range in MissionAnalyticsRange.values)
                    _Filter(
                      label: switch (range) {
                        MissionAnalyticsRange.all => 'All loaded',
                        MissionAnalyticsRange.last7 =>
                          strings.missionAnalyticsLast7,
                        MissionAnalyticsRange.last30 =>
                          strings.missionAnalyticsLast30,
                      },
                      selected: _range == range,
                      onSelected: (_) => setState(() {
                        if (_range != range) _clearSample();
                        _range = range;
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              if (usage.sessionCount > 0) ...[
                Wrap(
                  spacing: 6,
                  children: [
                    for (final name in const [
                      'Overview',
                      'Heatmap',
                      'Agents',
                      'Costs',
                      'Cache',
                      'Tools',
                      'Performance',
                    ])
                      _Filter(
                        label: name,
                        selected: _panel == name,
                        onSelected: (_) => setState(() => _panel = name),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
              if (usage.sessionCount == 0)
                Text(
                  widget.stale
                      ? strings.missionAnalyticsStaleEmpty
                      : strings.missionAnalyticsEmpty,
                )
              else if (_panel != 'Overview')
                _Panel(
                  key: ValueKey((_panel, _range, loadedAt)),
                  name: _panel,
                  usage: usage,
                  sample: _sample,
                  loading: _loadingSample,
                  analyze: widget.history != null && !widget.stale
                      ? () => _analyze(usage)
                      : null,
                )
              else ...[
                _Overview(usage, number),
                if (usage.periods.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _Starts(key: ValueKey((_range, loadedAt)), usage: usage),
                ],
                if (usage.uncharted > 0)
                  Text(
                    '${usage.uncharted} outside the chart: missing or invalid start time.',
                  ),
                if (usage.rows.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _Breakdown(
                    key: ValueKey(('groups', _range, loadedAt)),
                    usage: usage,
                  ),
                ],
              ],
              const SizedBox(height: 16),
              Text(
                strings.missionAnalyticsScope,
                style: theme.textTheme.bodySmall,
              ),
              if (widget.workspaceLabel != null)
                Text(
                  strings.missionAnalyticsWorkspaceScope,
                  style: theme.textTheme.bodySmall,
                ),
              Text(
                'Dates use local session starts through the snapshot. Token counts cover whole sessions, not daily use.',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Starts extends StatefulWidget {
  const _Starts({super.key, required this.usage});
  final MissionAnalytics usage;
  @override
  State<_Starts> createState() => _StartsState();
}

class _StartsState extends State<_Starts> {
  int? _selected;
  @override
  Widget build(BuildContext context) {
    final periods = widget.usage.periods;
    final peak = periods.reduce(
      (a, b) => a.sessions.length > b.sessions.length ? a : b,
    );
    final index = _selected == null
        ? periods.indexOf(peak)
        : math.min(_selected!, periods.length - 1);
    final current = periods[index];
    final cadence =
        periods.first.last.difference(periods.first.first).inDays + 1;
    final finalDays =
        periods.last.last.difference(periods.last.first).inDays + 1;
    final theme = Theme.of(context);
    final colors = theme.hermes;
    final date = DateFormat.yMMMd('en');
    final short = DateFormat.MMMd('en');
    String description(StartPeriod p) {
      final label = p.first == p.last
          ? date.format(p.first)
          : '${date.format(p.first)} – ${date.format(p.last)}';
      return '$label · ${p.sessions.length} ${p.sessions.length == 1 ? "start" : "starts"}';
    }

    void select(int i) => setState(() => _selected = i);
    final previous = index > 0 ? () => select(index - 1) : null;
    final next = index < periods.length - 1 ? () => select(index + 1) : null;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              Strings.of(context).missionAnalyticsStarts,
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 4),
            Text(
              cadence == 1
                  ? 'Starts on ${widget.usage.startsByDay.length} of ${periods.length} ${periods.length == 1 ? "day" : "days"} · Peak: ${peak.sessions.length}'
                  : '$cadence days per bar · Peak: ${peak.sessions.length}',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colors.accentText,
              ),
            ),
            Text(
              finalDays < cadence
                  ? 'Last bar: $finalDays ${finalDays == 1 ? "day" : "days"}, through snapshot time.'
                  : 'Last bar ends at snapshot time.',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 16),
            Semantics(
              label: 'Session starts',
              value: description(current),
              onIncrease: next,
              onDecrease: previous,
              increasedValue: next == null
                  ? null
                  : description(periods[index + 1]),
              decreasedValue: previous == null
                  ? null
                  : description(periods[index - 1]),
              child: LayoutBuilder(
                builder: (context, box) {
                  void pick(Offset at) => select(
                    (at.dx / box.maxWidth * periods.length).floor().clamp(
                      0,
                      periods.length - 1,
                    ),
                  );
                  return GestureDetector(
                    key: const ValueKey('start-bars'),
                    excludeFromSemantics: true,
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (event) => pick(event.localPosition),
                    onHorizontalDragUpdate: (event) =>
                        pick(event.localPosition),
                    child: SizedBox(
                      height: 120,
                      child: Stack(
                        children: [
                          for (final y in [0.0, 0.5, 1.0])
                            Align(
                              alignment: Alignment(0, 2 * y - 1),
                              child: Divider(height: 1, color: colors.divider),
                            ),
                          Row(
                            textDirection: TextDirection.ltr,
                            children: [
                              for (var i = 0; i < periods.length; i++)
                                Expanded(
                                  child: Center(
                                    child: Container(
                                      constraints: const BoxConstraints(
                                        maxWidth: 44,
                                      ),
                                      decoration: BoxDecoration(
                                        color: i == index
                                            ? colors.accent.withValues(
                                                alpha: 0.10,
                                              )
                                            : null,
                                        borderRadius: BorderRadius.circular(5),
                                      ),
                                      child: Align(
                                        alignment: Alignment.bottomCenter,
                                        child: FractionallySizedBox(
                                          widthFactor: 0.68,
                                          heightFactor:
                                              periods[i].sessions.length /
                                              peak.sessions.length,
                                          child: DecoratedBox(
                                            decoration: BoxDecoration(
                                              color: i == index
                                                  ? colors.accent
                                                  : colors.accent.withValues(
                                                      alpha: 0.52,
                                                    ),
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    short.format(periods.first.first),
                    style: theme.textTheme.labelMedium,
                  ),
                ),
                if (periods.length > 1)
                  Expanded(
                    child: Text(
                      short.format(periods.last.last),
                      textAlign: TextAlign.end,
                      style: theme.textTheme.labelMedium,
                    ),
                  ),
              ],
            ),
            Row(
              children: [
                IconButton(
                  tooltip: 'Previous period',
                  onPressed: previous,
                  icon: const Icon(Icons.chevron_left),
                ),
                Expanded(
                  child: Text(
                    description(current),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                IconButton(
                  tooltip: 'Next period',
                  onPressed: next,
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
            if (current.sessions.isNotEmpty)
              _Evidence(key: ValueKey(current.first), rows: current.sessions),
          ],
        ),
      ),
    );
  }
}

class _Evidence extends StatefulWidget {
  const _Evidence({super.key, required this.rows, this.expanded = false});
  final bool expanded;
  final List<Session> rows;
  @override
  State<_Evidence> createState() => _EvidenceState();
}

class _EvidenceState extends State<_Evidence> {
  late int limit = widget.expanded ? 5 : 0;
  @override
  Widget build(BuildContext context) {
    final rows = widget.rows;
    final number = NumberFormat.decimalPattern('en');
    String count(int? value) =>
        value == null || value < 0 ? '—' : number.format(value);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!widget.expanded)
          TextButton(
            onPressed: () => setState(() => limit = limit == 0 ? 5 : 0),
            child: Text(
              limit == 0 ? 'View sessions (${rows.length})' : 'Hide sessions',
            ),
          ),
        for (final row in rows.take(limit))
          Builder(
            builder: (context) {
              final sample = MissionUsageSample.fromSession(row);
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      row.title,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    if (row.id != row.title)
                      Text(
                        row.id,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    Text(
                      row.startedAt > 0 && row.startedAt <= 8640000000000
                          ? 'Started ${DateFormat('MMM d, y, HH:mm', 'en').format(DateTime.fromMillisecondsSinceEpoch((row.startedAt * 1000).floor()))} local'
                          : 'Start time not reported',
                    ),
                    Text(
                      'Source: ${AnalyticsDimension.sources.key(row) ?? "not reported"}',
                    ),
                    Text(
                      '${AnalyticsDimension.models.key(row) ?? AnalyticsDimension.models.missing} · ${AnalyticsDimension.profiles.key(row) ?? "No profile reported"}',
                    ),
                    Text(
                      'Input: ${count(sample.inputTokens)} · Output: ${count(sample.outputTokens)}',
                    ),
                    if (row.cacheReadTokens != null ||
                        row.cacheWriteTokens != null)
                      Text(
                        'Cache read: ${count(row.cacheReadTokens)} · Write: ${count(row.cacheWriteTokens)}',
                      ),
                    if (row.actualCostUsd case final v?) Text('Actual USD: $v'),
                    if (row.estimatedCostUsd case final v?)
                      Text('Estimated USD: $v'),
                  ],
                ),
              );
            },
          ),
        if (limit > 0 && rows.length > limit)
          TextButton(
            onPressed: () => setState(() => limit += 5),
            child: const Text('Show more sessions'),
          ),
      ],
    );
  }
}

class _Overview extends StatelessWidget {
  const _Overview(this.usage, this.number);
  final MissionAnalytics usage;
  final NumberFormat number;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.hermes;
    final strings = Strings.of(context);
    final share = usage.inputShare;
    final percent = ((share ?? 0) * 100).round();
    Widget metric(String label, int? value, Color color) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: theme.textTheme.labelMedium?.copyWith(
            color: colors.textSecondary,
          ),
        ),
        Text(
          value == null
              ? strings.missionAnalyticsNotReported
              : number.format(value),
          style:
              (value == null
                      ? theme.textTheme.bodyMedium
                      : theme.textTheme.headlineSmall)
                  ?.copyWith(color: color, fontWeight: FontWeight.w700),
        ),
      ],
    );
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            LayoutBuilder(
              builder: (context, box) {
                final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
                final cols = box.maxWidth >= 495 * scale
                    ? 3
                    : box.maxWidth >= 250 * scale
                    ? 2
                    : 1;
                final width = (box.maxWidth - 12 * (cols - 1)) / cols;
                return Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    SizedBox(
                      width: cols == 2 ? box.maxWidth : width,
                      child: metric(
                        strings.missionAnalyticsSessions,
                        usage.sessionCount,
                        colors.textPrimary,
                      ),
                    ),
                    SizedBox(
                      width: width,
                      child: metric(
                        strings.missionAnalyticsInput,
                        usage.inputTokens,
                        colors.accentText,
                      ),
                    ),
                    SizedBox(
                      width: width,
                      child: metric(
                        strings.missionAnalyticsOutput,
                        usage.outputTokens,
                        colors.textPrimary,
                      ),
                    ),
                  ],
                );
              },
            ),
            if (usage.inputPartial)
              Text(
                '${usage.inputCount} of ${usage.sessionCount} reported input',
                style: theme.textTheme.bodySmall,
              ),
            if (usage.outputPartial)
              Text(
                '${usage.outputCount} of ${usage.sessionCount} reported output',
                style: theme.textTheme.bodySmall,
              ),
            if (usage.inputPartial || usage.outputPartial)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  strings.missionAnalyticsPartial,
                  style: theme.textTheme.bodySmall,
                ),
              ),
            if (share != null) ...[
              const SizedBox(height: 14),
              ClipRRect(
                key: const ValueKey('token-mix'),
                borderRadius: BorderRadius.circular(6),
                child: SizedBox(
                  height: 10,
                  child: ColoredBox(
                    color: colors.secondary,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FractionallySizedBox(
                        widthFactor: share,
                        heightFactor: 1,
                        child: ColoredBox(color: colors.accent),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '$percent% input · ${100 - percent}% output',
                style: theme.textTheme.labelLarge,
              ),
              if (usage.pairedCount != usage.sessionCount)
                Text(
                  'Mix based on ${usage.pairedCount} of ${usage.sessionCount} sessions that reported both counts.',
                  style: theme.textTheme.bodySmall,
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Breakdown extends StatefulWidget {
  const _Breakdown({super.key, required this.usage});
  final MissionAnalytics usage;
  @override
  State<_Breakdown> createState() => _BreakdownState();
}

class _BreakdownState extends State<_Breakdown> {
  var dimension = AnalyticsDimension.models;
  var metric = AnalyticsMetric.sessions;
  var limit = 5;
  (String?,)? expanded;
  void reset() {
    expanded = null;
    limit = 5;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.hermes;
    final usage = widget.usage;
    final groups = AnalyticsGroup.rank(usage.rows, dimension, metric);
    final total = switch (metric) {
      AnalyticsMetric.sessions => usage.sessionCount,
      AnalyticsMetric.input => usage.inputTokens,
      AnalyticsMetric.output => usage.outputTokens,
    };
    final number = NumberFormat.decimalPattern('en');
    final percent = NumberFormat.percentPattern('en');
    final caption = switch (metric) {
      AnalyticsMetric.sessions => 'Share of loaded sessions',
      AnalyticsMetric.input => 'Share of reported input tokens',
      AnalyticsMetric.output => 'Share of reported output tokens',
    };
    Widget groupRow(AnalyticsGroup group) {
      final isOpen = expanded == (group.name,);
      final value = group.value;
      final share = value != null && total != null && total > 0
          ? value / total
          : null;
      final label = value == null
          ? 'Unreported'
          : share == null
          ? number.format(value)
          : '${number.format(value)} · ${percent.format(share)}';
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            expanded: isOpen,
            child: InkWell(
              onTap: () =>
                  setState(() => expanded = isOpen ? null : (group.name,)),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      children: [
                        Text(
                          group.name ?? dimension.missing,
                          style: theme.textTheme.titleSmall,
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                label,
                                style: theme.textTheme.labelLarge,
                              ),
                            ),
                            Icon(
                              isOpen ? Icons.expand_less : Icons.expand_more,
                              size: 20,
                            ),
                          ],
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    if (share != null)
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: SizedBox(
                          height: 8,
                          child: ColoredBox(
                            color: colors.surfaceVariant,
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: FractionallySizedBox(
                                widthFactor: share,
                                heightFactor: 1,
                                child: ColoredBox(
                                  color: metric == AnalyticsMetric.output
                                      ? colors.secondary
                                      : colors.accent,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (group.reporting < group.rows.length)
                      Text(
                        '${group.reporting} of ${group.rows.length} sessions reporting',
                        style: theme.textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (isOpen)
            _Evidence(
              key: ValueKey((dimension, group.name)),
              rows: group.rows,
              expanded: true,
            ),
        ],
      );
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Breakdown', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              children: [
                for (final d in AnalyticsDimension.values)
                  _Filter(
                    label: d.label,
                    selected: dimension == d,
                    onSelected: (_) => setState(() {
                      dimension = d;
                      reset();
                    }),
                  ),
              ],
            ),
            Wrap(
              spacing: 6,
              children: [
                for (final m in AnalyticsMetric.values)
                  _Filter(
                    label: m.label,
                    selected: metric == m,
                    onSelected: (_) => setState(() {
                      metric = m;
                      reset();
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (usage.concentration(groups, metric) case final insight?)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  '${insight.name} accounts for ${percent.format(insight.sessions)} of sessions and ${percent.format(insight.tokens)} of ${insight.metric.label.toLowerCase()} tokens.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colors.accentText,
                  ),
                ),
              ),
            Text(caption, style: theme.textTheme.bodySmall),
            for (final group in groups.take(limit)) groupRow(group),
            if (groups.length > limit)
              TextButton(
                onPressed: () => setState(() => limit += 5),
                child: Text('More ${dimension.label.toLowerCase()}'),
              ),
          ],
        ),
      ),
    );
  }
}

class _Filter extends StatelessWidget {
  const _Filter({
    required this.label,
    required this.selected,
    required this.onSelected,
  });
  final String label;
  final bool selected;
  final ValueChanged<bool> onSelected;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          fontFamily: theme.textTheme.labelLarge?.fontFamily,
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
      labelPadding: const EdgeInsets.symmetric(horizontal: 4),
      showCheckmark: false,
      selected: selected,
      onSelected: onSelected,
    );
  }
}
