import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../l10n/app_localizations.dart';
import '../models/mission_analytics.dart';
import '../models/session.dart';
import '../widgets/hermes_app_bar.dart';

/// Local view of the existing Mission Control session snapshot.
class MissionAnalyticsScreen extends StatefulWidget {
  const MissionAnalyticsScreen({
    super.key,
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
            Text(strings.missionAnalyticsScope),
            if (widget.workspaceLabel != null)
              Text(strings.missionAnalyticsWorkspaceScope),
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
                    ChoiceChip(
                      label: Text(switch (range) {
                        MissionAnalyticsRange.all =>
                          strings.missionAnalyticsAllLoaded,
                        MissionAnalyticsRange.last7 =>
                          strings.missionAnalyticsLast7,
                        MissionAnalyticsRange.last30 =>
                          strings.missionAnalyticsLast30,
                      }),
                      selected: _range == range,
                      onSelected: (_) => setState(() => _range = range),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              if (usage.sessionCount == 0)
                Text(
                  widget.stale
                      ? strings.missionAnalyticsStaleEmpty
                      : strings.missionAnalyticsEmpty,
                )
              else
                Card(
                  child: Column(
                    children: [
                      _Metric(
                        strings.missionAnalyticsSessions,
                        number.format(usage.sessionCount),
                      ),
                      _Metric(
                        strings.missionAnalyticsInput,
                        usage.inputTokens == null
                            ? strings.missionAnalyticsNotReported
                            : number.format(usage.inputTokens),
                        note: usage.inputPartial
                            ? strings.missionAnalyticsPartial
                            : null,
                      ),
                      _Metric(
                        strings.missionAnalyticsOutput,
                        usage.outputTokens == null
                            ? strings.missionAnalyticsNotReported
                            : number.format(usage.outputTokens),
                        note: usage.outputPartial
                            ? strings.missionAnalyticsPartial
                            : null,
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 8),
              Text(strings.missionAnalyticsRangeBasis),
              if (usage.startsByDay.isNotEmpty) ...[
                const SizedBox(height: 20),
                Text(
                  strings.missionAnalyticsStarts,
                  style: theme.textTheme.titleMedium,
                ),
                Text(strings.missionAnalyticsStartsBasis),
                ..._startBars(
                  usage.startsByDay,
                  number,
                  DateFormat.yMMMd(strings.localeName),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  List<Widget> _startBars(
    Map<DateTime, int> starts,
    NumberFormat number,
    DateFormat date,
  ) {
    final dates = starts.keys.toList()..sort((a, b) => b.compareTo(a));
    final max = starts.values.reduce(math.max);
    return [
      for (final day in dates)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('${date.format(day)}: ${number.format(starts[day])}'),
              const SizedBox(height: 4),
              ExcludeSemantics(
                child: LinearProgressIndicator(value: starts[day]! / max),
              ),
            ],
          ),
        ),
    ];
  }
}

class _Metric extends StatelessWidget {
  const _Metric(this.label, this.value, {this.note});

  final String label;
  final String value;
  final String? note;

  @override
  Widget build(BuildContext context) => ListTile(
    title: Text(label),
    subtitle: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(value, style: Theme.of(context).textTheme.titleMedium),
        if (note case final text?) Text(text),
      ],
    ),
  );
}
