import 'dart:async';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../models/session_activity_history.dart';
import 'hermes_app_bar.dart';

/// This view owns only its loaded pages; closing it discards them.
class SessionActivityHistoryView extends StatefulWidget {
  const SessionActivityHistoryView({
    super.key,
    required this.readPage,
    required this.isCurrentScope,
    required this.scopeChanges,
    this.connectionRevision,
    this.shareText,
  });

  static const title = 'Activity history';
  final Future<SessionActivityHistoryPage> Function(String? cursor) readPage;
  final bool Function() isCurrentScope;
  final Stream<void> scopeChanges;
  final Listenable? connectionRevision;
  final Future<void> Function(String text)? shareText;

  @override
  State<SessionActivityHistoryView> createState() =>
      _SessionActivityHistoryViewState();
}

class _SessionActivityHistoryViewState
    extends State<SessionActivityHistoryView> {
  final _records = <RecordedSessionActivity>[];
  final _seenIds = <String, int>{};
  final _usedCursors = <String>{};
  late final StreamSubscription<void> _scopeSubscription;
  String? _nextCursor;
  ActivityHistoryCoverage? _coverage;
  bool _gap = false;
  bool _failed = false;
  bool _loading = false;
  bool _stale = false;
  bool _sharing = false;

  static const _incomplete =
      'Some activity may be missing. This history is incomplete.';

  @override
  void initState() {
    super.initState();
    _scopeSubscription = widget.scopeChanges.listen((_) => _checkScope());
    widget.connectionRevision?.addListener(_checkScope);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.connectionRevision?.removeListener(_checkScope);
    unawaited(_scopeSubscription.cancel());
    super.dispose();
  }

  bool _checkScope() {
    if (!mounted || _stale) return false;
    if (widget.isCurrentScope()) return true;
    setState(() {
      _stale = true;
      _records.clear();
      _seenIds.clear();
      _usedCursors.clear();
      _nextCursor = null;
    });
    return false;
  }

  Future<void> _load() async {
    if (!_checkScope() || _loading || _sharing) return;
    final cursor = _nextCursor;
    setState(() {
      _failed = false;
      _loading = true;
    });
    try {
      final page = await widget.readPage(cursor);
      if (!_checkScope()) return;
      setState(() {
        _coverage = page.coverage;
        _gap |= page.hasGap;
        for (final event in page.events) {
          final seenSequence = _seenIds[event.id];
          if (seenSequence != null) {
            _gap |= seenSequence != event.sequence;
            continue;
          }
          if (_records.isNotEmpty) {
            final previous = _records.last.sequence;
            if (event.sequence <= previous) {
              _gap = true;
              continue;
            }
            _gap |= event.sequence - previous > 1;
          }
          _seenIds[event.id] = event.sequence;
          _records.add(event);
        }
        if (cursor != null) _usedCursors.add(cursor);
        final next = page.nextCursor;
        if (next != null && _usedCursors.contains(next)) {
          _gap = true;
          _nextCursor = null;
        } else {
          _nextCursor = next;
        }
        _loading = false;
      });
    } catch (_) {
      if (!_checkScope()) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  Future<void> _share() async {
    if (!_checkScope() || _sharing || _loading || _records.isEmpty) return;
    setState(() => _sharing = true);
    final selection = [
      'Activity history',
      'Loaded records only (${_records.length}) for this conversation.',
      if (_gap) _incomplete,
      if (_nextCursor != null) 'More records were not loaded.',
      if (_coverage == ActivityHistoryCoverage.unavailable || _failed)
        'Not all records could be loaded.',
    ];
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Share loaded records?'),
          content: Text(
            [
              ...selection.skip(1),
              'Includes recorded activity labels and times.',
            ].join('\n\n'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Share'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true || !_checkScope()) return;
      final text = [
        ...selection,
        '',
        for (final record in _records)
          '${record.recordedAt.toUtc().toIso8601String()}  ${record.label}',
      ].join('\n');
      final share = widget.shareText;
      if (share != null) {
        await share(text);
      } else {
        final box = context.findRenderObject();
        await Share.share(
          text,
          sharePositionOrigin: box is RenderBox && box.hasSize
              ? box.localToGlobal(Offset.zero) & box.size
              : null,
        );
      }
    } catch (_) {
      if (mounted && _checkScope()) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not share activity history.')),
        );
      }
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  List<Widget> _status() => [
    if (_coverage == ActivityHistoryCoverage.unavailable)
      const Text('Activity history is unavailable for this conversation.'),
    if (_coverage == ActivityHistoryCoverage.unavailable || _failed)
      const Text(
        'Activity history requires an authorized Dashboard connection.',
      ),
    if (_coverage == ActivityHistoryCoverage.neverRecorded)
      const Text('Activity was not recorded for this conversation.'),
    if (_gap) const Text(_incomplete),
    if (!_loading &&
        !_failed &&
        !_gap &&
        _nextCursor == null &&
        _coverage == ActivityHistoryCoverage.complete &&
        _records.isEmpty)
      const Text('No recorded activity.'),
  ];

  @override
  Widget build(BuildContext context) {
    final status = !_stale && widget.isCurrentScope() ? _status() : null;
    return Scaffold(
      appBar: HermesAppBar(
        title: const Text(SessionActivityHistoryView.title),
        actions: [
          if (status != null && _records.isNotEmpty)
            IconButton(
              tooltip: 'Share loaded records',
              onPressed: _loading || _sharing ? null : _share,
              icon: const Icon(Icons.share_outlined),
            ),
        ],
      ),
      body: SafeArea(
        child: status == null
            ? const Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                  'This conversation changed. Reopen activity history.',
                ),
              )
            : ListView.builder(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                itemCount: status.length + _records.length + 1,
                itemBuilder: (context, index) {
                  if (index < status.length) return status[index];
                  final recordIndex = index - status.length;
                  if (recordIndex == _records.length) {
                    if (_loading) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    if (_failed) {
                      return Column(
                        children: [
                          const Text('Could not load activity history.'),
                          TextButton(
                            onPressed: _load,
                            child: const Text('Retry'),
                          ),
                        ],
                      );
                    }
                    if (_nextCursor != null) {
                      return TextButton(
                        onPressed: _load,
                        child: const Text('Load more'),
                      );
                    }
                    return const SizedBox.shrink();
                  }
                  final record = _records[recordIndex];
                  final time = record.recordedAt.toLocal();
                  final material = MaterialLocalizations.of(context);
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(record.label),
                    subtitle: Text(
                      '${material.formatShortDate(time)} · '
                      '${material.formatTimeOfDay(TimeOfDay.fromDateTime(time))}',
                    ),
                  );
                },
              ),
      ),
    );
  }
}
