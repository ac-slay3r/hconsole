part of 'mission_analytics_screen.dart';

class _Panel extends StatefulWidget {
  const _Panel({
    super.key,
    required this.name,
    required this.usage,
    required this.sample,
    required this.analyze,
    required this.loading,
  });
  final AnalyticsSample? sample;
  final VoidCallback? analyze;
  final bool loading;
  final String name;
  final MissionAnalytics usage;
  @override
  State<_Panel> createState() => _PanelState();
}

class _PanelState extends State<_Panel> {
  int? selection;
  @override
  void didUpdateWidget(covariant _Panel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sample != widget.sample && widget.name == 'Performance') {
      selection = null;
    }
  }

  MissionAnalytics get report => widget.usage;
  ThemeData get theme => Theme.of(context);
  HermesThemeColors get colors => theme.hermes;
  Widget note(String text) => Text(text, style: theme.textTheme.bodySmall);
  Widget title(String text) => Text(text, style: theme.textTheme.titleMedium);
  Widget highlight(String text) => Text(
    text,
    style: theme.textTheme.titleSmall?.copyWith(color: colors.accentText),
  );
  Widget box(List<Widget> content) => Card(
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: content,
      ),
    ),
  );
  @override
  Widget build(BuildContext context) => switch (widget.name) {
    'Heatmap' => heatmap(),
    'Agents' => agents(),
    'Costs' => costs(),
    'Cache' => cache(),
    'Tools' => tools(),
    'Performance' => performance(),
    _ => const SizedBox.shrink(),
  };

  Widget heatmap() {
    const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    String hour(int h) => h.toString().padLeft(2, '0');
    final bins = List.generate(42, (_) => <Session>[]);
    for (final p in report.periods) {
      for (final row in p.sessions) {
        final d = DateTime.fromMillisecondsSinceEpoch(
          (row.startedAt * 1000).floor(),
        );
        bins[(d.weekday - 1) * 6 + d.hour ~/ 4].add(row);
      }
    }
    final peak = bins.map((b) => b.length).reduce(math.max);
    final index = selection ?? bins.indexWhere((b) => b.length == peak);
    String description(int i) {
      final start = i % 6 * 4;
      final n = bins[i].length;
      return '${days[i ~/ 6]} · ${hour(start)}:00–${hour(start + 3)}:59 · $n ${n == 1 ? "start" : "starts"}';
    }

    Widget cell(int i) {
      final n = bins[i].length;
      final selected = index == i;
      final fill = Color.lerp(
        colors.surfaceVariant,
        colors.accent,
        n == 0 ? 0 : 0.2 + 0.8 * n / peak,
      )!;
      return Expanded(
        child: Semantics(
          label: description(i),
          selected: selected,
          button: true,
          child: GestureDetector(
            key: ValueKey('heat-${i ~/ 6 + 1}-${i % 6 * 4}'),
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => selection = i),
            child: Container(
              margin: const EdgeInsets.all(2),
              height: 38,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: fill,
                borderRadius: BorderRadius.circular(6),
                border: selected
                    ? Border.all(color: colors.textPrimary, width: 2)
                    : null,
              ),
              child: ExcludeSemantics(
                child: n > 0
                    ? FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          '$n',
                          style: theme.textTheme.labelLarge?.copyWith(
                            color:
                                ThemeData.estimateBrightnessForColor(fill) ==
                                    Brightness.dark
                                ? Colors.white
                                : Colors.black,
                          ),
                        ),
                      )
                    : null,
              ),
            ),
          ),
        ),
      );
    }

    return box([
      title('When sessions start'),
      note(
        'Local time · Each column covers four hours. Select a cell for its sessions.',
      ),
      if (peak == 0)
        const Text('No valid start times in this selection.')
      else ...[
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, box) {
            final width = math.min(
              box.maxWidth * 0.25,
              MediaQuery.textScalerOf(context).scale(38),
            );
            return Column(
              children: [
                Row(
                  children: [
                    SizedBox(width: width),
                    for (var h = 0; h < 24; h += 4)
                      Expanded(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            hour(h),
                            style: theme.textTheme.labelMedium,
                          ),
                        ),
                      ),
                  ],
                ),
                for (var d = 0; d < 7; d++)
                  Row(
                    children: [
                      SizedBox(
                        width: width,
                        child: FittedBox(
                          alignment: Alignment.centerLeft,
                          fit: BoxFit.scaleDown,
                          child: Text(
                            days[d],
                            style: theme.textTheme.labelMedium,
                          ),
                        ),
                      ),
                      for (var i = 0; i < 6; i++) cell(d * 6 + i),
                    ],
                  ),
              ],
            );
          },
        ),
        const SizedBox(height: 12),
        highlight(description(index)),
        if (bins[index].isNotEmpty)
          _Evidence(key: ValueKey(index), rows: bins[index]),
      ],
      if (report.uncharted > 0)
        note('${report.uncharted} sessions excluded without valid starts.'),
    ]);
  }

  int shown = 6;
  int linkedShown = 5;
  String? focus;
  String? inspect;
  Widget agents() {
    final groups = AnalyticsGroup.rank(
      report.rows,
      AnalyticsDimension.profiles,
      AnalyticsMetric.sessions,
    );
    final group = groups[math.min(selection ?? 0, groups.length - 1)];
    final byId = <String, Session>{};
    final duplicate = <String>{};
    for (final row in group.rows) {
      if (byId.containsKey(row.id)) duplicate.add(row.id);
      byId[row.id] = row;
    }
    final links = <String, List<Session>>{};
    if (group.name != null) {
      for (final row in group.rows) {
        final parent = row.parentSessionId;
        if (parent == null ||
            parent == row.id ||
            !byId.containsKey(parent) ||
            duplicate.contains(parent) ||
            duplicate.contains(row.id)) {
          continue;
        }
        (links[parent] ??= []).add(row);
      }
    }
    final sorted = group.rows.toList()
      ..sort((a, b) {
        final byLinks = (links[b.id]?.length ?? 0).compareTo(
          links[a.id]?.length ?? 0,
        );
        return byLinks == 0 ? b.startedAt.compareTo(a.startedAt) : byLinks;
      });
    Widget edge(Session row, {required bool child}) {
      final selected = child ? inspect == row.id : focus == row.id;
      final children = links[row.id] ?? const <Session>[];
      final kind = row.source == 'subagent' ? 'Delegated' : 'Linked';
      return Padding(
        padding: EdgeInsets.only(left: child ? 18 : 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.subdirectory_arrow_right,
                  size: 20,
                  color: colors.textSecondary,
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Material(
                      color: selected
                          ? colors.accent.withValues(alpha: 0.14)
                          : colors.surfaceVariant,
                      borderRadius: BorderRadius.circular(10),
                      child: Semantics(
                        button: true,
                        expanded: selected,
                        child: InkWell(
                          onTap: () => setState(() {
                            if (child) {
                              inspect = selected ? null : row.id;
                            } else {
                              focus = selected ? null : row.id;
                              inspect = null;
                              linkedShown = 5;
                            }
                          }),
                          child: Padding(
                            padding: const EdgeInsets.all(10),
                            child: Row(
                              children: [
                                Icon(
                                  child
                                      ? Icons.account_tree_outlined
                                      : Icons.chat_bubble_outline,
                                  size: 17,
                                  color: colors.accentText,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        child
                                            ? '$kind · ${row.title}'
                                            : row.title,
                                        style: theme.textTheme.titleSmall,
                                      ),
                                      note('${row.model} · ${row.id}'),
                                    ],
                                  ),
                                ),
                                if (!child && children.isNotEmpty)
                                  Text('${children.length}'),
                                Icon(
                                  selected
                                      ? Icons.expand_less
                                      : Icons.expand_more,
                                  size: 18,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (selected) ...[
              if (!child) ...[
                for (final c in children.take(linkedShown))
                  edge(c, child: true),
                if (children.length > linkedShown)
                  TextButton(
                    onPressed: () => setState(() => linkedShown += 5),
                    child: const Text('More links'),
                  ),
              ],
              _Evidence(rows: [row], expanded: true),
            ],
          ],
        ),
      );
    }

    return box([
      title('Agent relationships'),
      note(
        'Profile → sessions → linked work. Only visible links in this selection are shown. A parent alone does not prove delegation.',
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 6,
        children: [
          for (var i = 0; i < groups.length; i++)
            _Filter(
              label:
                  '${groups[i].name ?? "Unassigned"} · ${groups[i].rows.length}',
              selected: groups[i] == group,
              onSelected: (_) => setState(() {
                selection = i;
                focus = inspect = null;
                shown = 6;
              }),
            ),
        ],
      ),
      const SizedBox(height: 8),
      Row(
        children: [
          Icon(Icons.hub_outlined, color: colors.accentText),
          const SizedBox(width: 8),
          Expanded(child: highlight(group.name ?? 'No profile reported')),
        ],
      ),
      if (links.isEmpty)
        note('No same-profile parent links reported in this selection.'),
      for (final row in sorted.take(shown)) edge(row, child: false),
      if (shown < sorted.length)
        TextButton(
          onPressed: () => setState(() => shown += 6),
          child: const Text('Show more sessions'),
        ),
    ]);
  }

  Widget bar(String label, String value, double share, {Color? color}) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 8,
              children: [
                Text(label, style: theme.textTheme.titleSmall),
                Text(value, style: theme.textTheme.labelLarge),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(5),
              child: SizedBox(
                height: 9,
                child: ColoredBox(
                  color: colors.surfaceVariant,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(
                      widthFactor: share.isFinite ? share.clamp(0, 1) : 0,
                      heightFactor: 1,
                      child: ColoredBox(color: color ?? colors.accent),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );

  Widget plot(
    String key,
    List<double?> values,
    List<String> labels, {
    required int chosen,
    required ValueChanged<int> select,
  }) {
    final max = values.whereType<double>().fold(0.0, math.max);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        Row(
          children: [
            for (var i = 0; i < values.length; i++)
              Expanded(
                child: Semantics(
                  button: true,
                  selected: i == chosen,
                  label: labels[i],
                  child: GestureDetector(
                    key: ValueKey('$key-$i'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => select(i),
                    child: Container(
                      height: 112,
                      alignment: Alignment.bottomCenter,
                      color: i == chosen
                          ? colors.accent.withValues(alpha: 0.13)
                          : null,
                      child: values[i] == null
                          ? ExcludeSemantics(
                              child: FittedBox(
                                child: Text(
                                  '–',
                                  style: theme.textTheme.labelMedium,
                                ),
                              ),
                            )
                          : FractionallySizedBox(
                              widthFactor: 0.7,
                              heightFactor: max == 0
                                  ? 0.02
                                  : math.max(0.02, values[i]! / max),
                              child: Container(
                                constraints: const BoxConstraints(maxWidth: 42),
                                decoration: BoxDecoration(
                                  color: i == chosen
                                      ? colors.accent
                                      : colors.secondary,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                            ),
                    ),
                  ),
                ),
              ),
          ],
        ),
        Row(
          children: [
            IconButton(
              tooltip: 'Previous point',
              onPressed: chosen > 0 ? () => select(chosen - 1) : null,
              icon: const Icon(Icons.chevron_left),
            ),
            Expanded(
              child: Text(
                labels[chosen],
                textAlign: TextAlign.center,
                style: theme.textTheme.labelLarge,
              ),
            ),
            IconButton(
              tooltip: 'Next point',
              onPressed: chosen < values.length - 1
                  ? () => select(chosen + 1)
                  : null,
              icon: const Icon(Icons.chevron_right),
            ),
          ],
        ),
      ],
    );
  }

  bool? estimate;
  String money(double v) => v > 0 && v < 0.01
      ? r'<$0.01'
      : NumberFormat.currency(
          locale: 'en_US',
          symbol: r'$',
          decimalDigits: 2,
        ).format(v);
  Widget costs() {
    final estimated =
        estimate ?? !report.rows.any((r) => r.actualCostUsd != null);
    double? cost(Session row) =>
        estimated ? row.estimatedCostUsd : row.actualCostUsd;
    final data = report.rows.where((r) => cost(r) != null).toList();
    double sum(Iterable<Session> rows) =>
        rows.fold<double>(0, (n, row) => n + (cost(row) ?? 0));
    final total = sum(data);
    final periods = report.periods;
    String days(StartPeriod p) {
      final n = p.last.difference(p.first).inDays + 1;
      return '$n ${n == 1 ? "day" : "days"}';
    }

    final date = DateFormat.yMMMd('en');
    final values = <double?>[];
    final labels = <String>[];
    for (final p in periods) {
      final n = p.sessions.where((r) => cost(r) != null).length;
      final v = n == 0 ? null : sum(p.sessions);
      values.add(v);
      final span = p.first == p.last
          ? date.format(p.first)
          : '${date.format(p.first)} – ${date.format(p.last)}';
      labels.add(
        '$span · ${p.sessions.isEmpty
            ? "No starts"
            : v == null
            ? "Not reported"
            : "${money(v)} · $n/${p.sessions.length} reported"}',
      );
    }
    final peak = values.whereType<double>().fold(0.0, math.max);
    final index = selection ?? math.max(0, values.indexOf(peak));
    final models = AnalyticsGroup.rank(
      data,
      AnalyticsDimension.models,
      AnalyticsMetric.sessions,
    )..sort((a, b) => sum(b.rows).compareTo(sum(a.rows)));
    return box([
      title('Session costs'),
      note(
        'USD by session start, not the date billed. Estimates and actuals are never added together.',
      ),
      Wrap(
        spacing: 8,
        children: [
          for (final useEstimate in [false, true])
            _Filter(
              label: useEstimate ? 'Estimated' : 'Actual',
              selected: estimated == useEstimate,
              onSelected: (_) => setState(() {
                estimate = useEstimate;
                selection = null;
              }),
            ),
        ],
      ),
      if (data.isEmpty || !total.isFinite)
        const Text('No usable costs reported for this selection.')
      else ...[
        highlight('${estimated ? "Estimated" : "Actual"} · ${money(total)}'),
        note('${data.length} of ${report.rows.length} sessions reporting'),
        if (values.any((v) => v != null)) ...[
          note(
            '${days(periods.first)} per bar · Last bar: ${days(periods.last)}, through snapshot time. A dash means no value.',
          ),
          plot(
            'cost',
            values,
            labels,
            chosen: index,
            select: (i) => setState(() => selection = i),
          ),
          if (periods[index].sessions.isNotEmpty)
            _Evidence(
              key: ValueKey((estimated, index)),
              rows: periods[index].sessions,
            ),
        ],
        if (report.uncharted > 0)
          note(
            'Undated or invalid starts are excluded from the chart, not the total.',
          ),
        const SizedBox(height: 12),
        title('By model'),
        for (final g in models.take(shown))
          bar(
            g.name ?? 'Default / unspecified',
            money(sum(g.rows)),
            total > 0 ? sum(g.rows) / total : 0,
          ),
        if (models.length > shown)
          TextButton(
            onPressed: () => setState(() => shown += 6),
            child: const Text('More models'),
          ),
      ],
    ]);
  }

  Widget cache() {
    final rows = report.rows
        .where(
          (r) =>
              MissionUsageSample.fromSession(r).inputTokens != null &&
              r.cacheReadTokens != null &&
              r.cacheWriteTokens != null,
        )
        .toList();
    final read = rows.fold<int>(0, (n, r) => n + r.cacheReadTokens!);
    final write = rows.fold<int>(0, (n, r) => n + r.cacheWriteTokens!);
    final input = rows.fold<int>(0, (n, r) => n + r.inputTokens);
    final total = read + write + input;
    final number = NumberFormat.decimalPattern('en');
    final percent = NumberFormat.percentPattern('en');
    return box([
      title('Cache efficiency'),
      note(
        'Cache reads divided by input, cache reads and cache writes combined. This measures tokens, not requests.',
      ),
      const SizedBox(height: 12),
      if (total > 0)
        highlight('${percent.format(read / total)} of prompt tokens reused')
      else
        Text(
          rows.isEmpty
              ? 'No complete cache reports.'
              : 'No prompt tokens in complete reports.',
        ),
      note(
        '${rows.length} of ${report.rows.length} sessions with all three counts',
      ),
      if (rows.isNotEmpty) ...[
        bar(
          'Read from cache',
          number.format(read),
          total > 0 ? read / total : 0,
        ),
        bar(
          'Written to cache',
          number.format(write),
          total > 0 ? write / total : 0,
          color: colors.secondary,
        ),
        bar(
          'Other input',
          number.format(input),
          total > 0 ? input / total : 0,
          color: colors.textSecondary,
        ),
        _Evidence(rows: rows),
      ],
      if (rows.length != report.sessionCount) ...[
        const Divider(),
        title('All reported counts'),
        for (final entry in {
          'Read': report.rows.map((r) => r.cacheReadTokens).whereType<int>(),
          'Write': report.rows.map((r) => r.cacheWriteTokens).whereType<int>(),
        }.entries)
          Text(
            '${entry.key}: ${entry.value.isEmpty ? "Not reported" : number.format(entry.value.fold<int>(0, (n, v) => n + v))} · ${entry.value.length}/${report.sessionCount} sessions',
          ),
      ],
    ]);
  }

  Widget tools() {
    final rows = report.rows
        .where((r) => r.toolCallCountPublished || r.toolCallCount > 0)
        .toList();
    int count(Iterable<Session> rows) =>
        rows.fold<int>(0, (n, r) => n + r.toolCallCount);
    final total = count(rows);
    final groups = AnalyticsGroup.rank(
      rows,
      AnalyticsDimension.models,
      AnalyticsMetric.sessions,
    )..sort((a, b) => count(b.rows).compareTo(count(a.rows)));
    return box([
      title('Tool usage'),
      const SizedBox(height: 8),
      ...history(true),
      const Divider(),
      if (rows.isEmpty)
        const Text('Tool call totals not reported.')
      else ...[
        highlight('$total tool ${total == 1 ? "call" : "calls"}'),
        note('${rows.length} of ${report.sessionCount} sessions reporting'),
        const SizedBox(height: 12),
        title('By session model'),
        for (final g in groups.take(shown))
          bar(
            g.name ?? 'Default / unspecified',
            '${count(g.rows)}',
            total == 0 ? 0 : count(g.rows) / total,
          ),
        if (shown < groups.length)
          TextButton(
            onPressed: () => setState(() => shown += 6),
            child: const Text('More models'),
          ),
      ],
    ]);
  }

  Widget performance() {
    final counts = <String, int>{};
    for (final row in report.rows) {
      final reason = row.endReason?.trim();
      if (reason != null && reason.isNotEmpty) {
        counts[reason] = (counts[reason] ?? 0) + 1;
      }
    }
    final total = counts.values.fold<int>(0, (a, b) => a + b);
    final errors = counts.entries
        .where(
          (e) => const {
            'error',
            'failed',
            'failure',
            'crash',
            'timeout',
          }.contains(e.key.toLowerCase()),
        )
        .fold<int>(0, (n, e) => n + e.value);
    final ranked = counts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return box([
      title('Reply times & failures'),
      ...history(false),
      const Divider(),
      title('Session end reasons'),
      if (total == 0)
        const Text('No end reasons reported.')
      else ...[
        highlight(
          '$errors error ${errors == 1 ? "closure" : "closures"} · $total reported ${total == 1 ? "reason" : "reasons"}',
        ),
        note(
          'Error, failed, failure, crash and timeout are counted. Other endings do not necessarily mean success.',
        ),
        for (final entry in ranked.take(shown))
          bar(entry.key, '${entry.value}', entry.value / total),
        if (ranked.length > shown)
          TextButton(
            onPressed: () => setState(() => shown += 6),
            child: const Text('More reasons'),
          ),
      ],
    ]);
  }

  List<Widget> history(bool tools) {
    final sample = widget.sample;
    if (widget.analyze == null) {
      return [
        note(
          tools
              ? 'Tool names require scoped history access.'
              : 'Reply times require scoped history access.',
        ),
      ];
    }
    if (widget.loading) {
      return [const LinearProgressIndicator(), note('Reading recent history…')];
    }
    if (sample == null) {
      return [
        note(
          'Read up to 100 recent messages from each of the six newest eligible sessions for tool names, reply times and failure markers. Analysis stays on this device. Message text is not saved by Analytics.',
        ),
        TextButton(
          onPressed: widget.analyze,
          child: const Text('Analyze recent history'),
        ),
      ];
    }
    final labels = sample.tools.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final total = sample.tools.values.fold<int>(0, (a, b) => a + b);
    final sorted = sample.replies.map((p) => p.seconds).toList()..sort();
    final n = sorted.length;
    final points = sample.replies.skip(math.max(0, n - 24)).toList();
    final failures = sample.failures.length;
    final fmt = DateFormat('MMM d, HH:mm:ss', 'en');
    return [
      const SizedBox(height: 8),
      note(
        '${sample.verified} of ${sample.attempted} sampled sessions verified',
      ),
      if (sample.verified == 0)
        note(
          'No verified history. A dated session, named profile and matching server response are required.',
        )
      else if (tools) ...[
        title('Named tool results'),
        note(
          'Recent message sample only. Result rows may differ from call totals.',
        ),
        if (labels.isEmpty)
          const Text('No named results found in this sample.'),
        for (final group in labels.take(shown))
          bar(group.key, '${group.value}', group.value / total),
        if (labels.length > shown)
          TextButton(
            onPressed: () => setState(() => shown += 6),
            child: const Text('More tools'),
          ),
      ] else ...[
        note(
          'From the last user message to the first recorded text reply without tool calls. Includes tool time, not time to first token.',
        ),
        if (n == 0)
          const Text('No timed replies in this sample.')
        else ...[
          const SizedBox(height: 10),
          highlight(
            'Median reply · ${((sorted[n ~/ 2] + sorted[(n - 1) ~/ 2]) / 2).toStringAsFixed(1)} s',
          ),
          note('Latest ${points.length} of $n timed replies · oldest first'),
          plot(
            'reply',
            [for (final point in points) point.seconds],
            [
              for (final point in points)
                '${fmt.format(DateTime.fromMillisecondsSinceEpoch((point.end * 1000).floor()))} · ${point.seconds.toStringAsFixed(1)} s',
            ],
            chosen: selection ?? points.length - 1,
            select: (i) => setState(() => selection = i),
          ),
        ],
        highlight(
          '$failures recorded ${failures == 1 ? "failure" : "failures"}',
        ),
        if (failures > 0)
          note(
            'Last failure · ${fmt.format(DateTime.fromMillisecondsSinceEpoch((sample.failures.reduce(math.max) * 1000).floor()))}',
          ),
        note(
          'Counts explicit failure markers in sampled messages, not the overall failure rate.',
        ),
      ],
      TextButton(
        onPressed: widget.analyze,
        child: const Text('Resample history'),
      ),
    ];
  }
}
