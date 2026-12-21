import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../services/voice/voice_reference_edit.dart';
import '../widgets/hermes_ui.dart' show HermesSwitchTile;

/// Opens a device-local editor. Returns a new WAV only on explicit acceptance;
/// Back and Cancel return null. Invalid/over-limit input throws FormatException.
/// No profile or audio files are written here. Use the caller's fenced local
/// audition callbacks: [play] lasts through playback and invoking [stop] must
/// immediately revoke any in-flight playback or preparation, before awaiting.
Future<Uint8List?> showVoiceReferenceEditor(
  BuildContext context, {
  required Uint8List wav,
  required Future<void> Function(Uint8List) play,
  required Future<void> Function() stop,
}) async {
  if (!context.mounted) return null;
  final edit = VoiceReferenceEdit(wav);
  return Navigator.of(context).push<Uint8List>(
    _VoiceReferenceRoute(
      builder: (_) => _ReferenceEditor(edit: edit, play: play, stop: stop),
    ),
  );
}

class _VoiceReferenceRoute extends MaterialPageRoute<Uint8List> {
  _VoiceReferenceRoute({required super.builder});

  VoidCallback? onCovered;

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    super.didChangeNext(nextRoute);
    if (nextRoute != null) onCovered?.call();
  }
}

class _ReferenceEditor extends StatefulWidget {
  const _ReferenceEditor({
    required this.edit,
    required this.play,
    required this.stop,
  });

  final VoiceReferenceEdit edit;
  final Future<void> Function(Uint8List) play;
  final Future<void> Function() stop;

  @override
  State<_ReferenceEditor> createState() => _ReferenceEditorState();
}

class _ReferenceEditorState extends State<_ReferenceEditor>
    with WidgetsBindingObserver {
  VoiceReferenceEdit get _edit => widget.edit;
  int _start = 0;
  late int _end = _edit.frameCount;
  int? _cursor;
  late bool _foreground;
  bool _retired = false;
  bool _playing = false;
  bool _dispatched = false;
  bool _playError = false;
  bool _quietSelection = false;
  bool _adjustLevel = false;
  int _previewEpoch = 0;
  Future<void>? _pendingStop;
  _VoiceReferenceRoute? _route;

  bool get _canTrim => _edit.frameCount > _edit.minimumTrimFrames;
  bool get _changed => _adjustLevel || _start != 0 || _end != _edit.frameCount;
  bool get _canAct =>
      mounted && _foreground && !_retired && _route?.isCurrent == true;

  @override
  void initState() {
    super.initState();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context) as _VoiceReferenceRoute;
    if (identical(route, _route)) return;
    _route?.onCovered = null;
    _route = route..onCovered = _covered;
  }

  void _covered() {
    if (mounted && !_retired) setState(_revokePreview);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) _revokePreview();
    if (mounted && !_retired) setState(() {});
  }

  void _retire() {
    if (_retired) return;
    _retired = true;
    _revokePreview();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _route?.onCovered = null;
    _retire();
    super.dispose();
  }

  void _revokePreview() {
    _previewEpoch++;
    _playing = false;
    _playError = false;
    if (_dispatched) {
      _dispatched = false;
      _pendingStop = Future<void>.sync(
        widget.stop,
      ).then<void>((_) {}, onError: (Object _, StackTrace _) {});
    }
  }

  Future<void> _play(Uint8List Function() buildPreview) async {
    if (!_canAct) return;
    _revokePreview();
    final epoch = _previewEpoch;
    setState(() => _playing = true);
    try {
      final stopping = _pendingStop;
      if (stopping != null) await stopping;
      if (!_canAct || epoch != _previewEpoch) return;
      final bytes = buildPreview();
      _dispatched = true;
      await widget.play(bytes);
    } catch (_) {
      if (_canAct && epoch == _previewEpoch) _playError = true;
    } finally {
      if (epoch == _previewEpoch) {
        _dispatched = false;
        _playing = false;
        if (_canAct) setState(() {});
      }
    }
  }

  void _changeTrim({int? start, int? end}) {
    if (!_canAct) return;
    final nextStart = start?.clamp(0, _end - _edit.minimumTrimFrames) ?? _start;
    final nextEnd =
        end?.clamp(nextStart + _edit.minimumTrimFrames, _edit.frameCount) ??
        _end;
    if (nextStart == _start && nextEnd == _end) return;
    _revokePreview();
    setState(() {
      _start = nextStart;
      _end = nextEnd;
      final cursor = _cursor;
      if (cursor != null) _cursor = _position(cursor);
      _quietSelection = false;
    });
  }

  int _position(int frame) =>
      frame.clamp(_start, math.max(_start, _end - _edit.sampleRate ~/ 5));

  void _auditionAt(int frame) {
    if (!_canAct) return;
    final start = _position(frame);
    setState(() => _cursor = start);
    unawaited(_play(() => _edit.scrub(start: start, end: _end)));
  }

  void _use() {
    if (!_changed || !_canAct) return;
    if (!_edit.hasSignal(start: _start, end: _end)) {
      setState(() => _quietSelection = true);
      return;
    }
    final bytes = _selection(adjustLevel: _adjustLevel);
    _retire();
    Navigator.of(context).pop(bytes);
  }

  Uint8List _selection({bool adjustLevel = false}) =>
      _end - _start < _edit.minimumTrimFrames
      ? _edit.original()
      : _edit.render(start: _start, end: _end, adjustLevel: adjustLevel);

  String _time(int frame) =>
      '${(frame / _edit.sampleRate).toStringAsFixed(2)} s';

  Widget _waveform(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        int frameAt(double x) => (x / width * _edit.frameCount).round();
        final cursor = _cursor ?? _start;
        final next = _position(cursor + _edit.sampleRate);
        final previous = _position(cursor - _edit.sampleRate);
        return Semantics(
          label: 'Waveform scrub position',
          value: _time(cursor),
          onTap: _foreground ? () => _auditionAt(cursor) : null,
          increasedValue: _foreground && next > cursor ? _time(next) : null,
          decreasedValue: _foreground && previous < cursor
              ? _time(previous)
              : null,
          onIncrease: _foreground && next > cursor
              ? () => _auditionAt(next)
              : null,
          onDecrease: _foreground && previous < cursor
              ? () => _auditionAt(previous)
              : null,
          child: GestureDetector(
            key: const ValueKey('voice-reference-waveform'),
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTapUp: (details) =>
                _auditionAt(frameAt(details.localPosition.dx)),
            onHorizontalDragUpdate: (details) {
              if (!_canAct) return;
              setState(
                () => _cursor = _position(frameAt(details.localPosition.dx)),
              );
            },
            onHorizontalDragEnd: (_) => _auditionAt(_cursor ?? _start),
            child: SizedBox(
              height: 100,
              width: double.infinity,
              child: CustomPaint(
                painter: _WaveformPainter(
                  analysis: _edit.analysis,
                  frames: _edit.frameCount,
                  start: _start,
                  end: _end,
                  cursor: _cursor,
                  colors: colors,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final analysis = _edit.analysis;
    final clips = analysis.clippedFrames;
    return PopScope<Uint8List>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _retire();
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Edit reference recording')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const Text('Edit on this device. Your original is not changed.'),
              const SizedBox(height: 12),
              const Text(
                'Tap or drag to hear up to 3 seconds of original audio from that point in the selection.',
              ),
              const SizedBox(height: 8),
              _waveform(context),
              const SizedBox(height: 8),
              Text(
                'Possible clipping: $clips ${clips == 1 ? 'sample' : 'samples'}',
              ),
              Text(
                'Quiet sections (0.5 s or longer): ${analysis.silences.length}',
              ),
              const SizedBox(height: 16),
              Text('Trim start: ${_time(_start)}'),
              Slider(
                key: const ValueKey('voice-reference-trim-start'),
                value: _start.toDouble(),
                max: _edit.frameCount.toDouble(),
                onChanged: _canTrim && _foreground
                    ? (value) => _changeTrim(start: value.round())
                    : null,
                semanticFormatterCallback: (value) =>
                    'Trim start at ${_time(value.round())}',
              ),
              Text('Trim end: ${_time(_end)}'),
              Slider(
                key: const ValueKey('voice-reference-trim-end'),
                value: _end.toDouble(),
                max: _edit.frameCount.toDouble(),
                onChanged: _canTrim && _foreground
                    ? (value) => _changeTrim(end: value.round())
                    : null,
                semanticFormatterCallback: (value) =>
                    'Trim end at ${_time(value.round())}',
              ),
              Text('Selected: ${_time(_end - _start)}'),
              if (!_canTrim)
                const Text('Trimming requires more than one second.'),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton(
                    onPressed: _foreground
                        ? () => _play(() => _selection())
                        : null,
                    child: Text(
                      _adjustLevel ? 'Play before' : 'Play selection',
                    ),
                  ),
                  if (_adjustLevel)
                    OutlinedButton(
                      onPressed: _foreground
                          ? () => _play(() => _selection(adjustLevel: true))
                          : null,
                      child: const Text('Play after'),
                    ),
                  if (_playing)
                    OutlinedButton(
                      onPressed: () => setState(_revokePreview),
                      child: const Text('Stop preview'),
                    ),
                ],
              ),
              if (_playError) const Text('Could not play the recording.'),
              const SizedBox(height: 12),
              HermesSwitchTile(
                contentPadding: EdgeInsets.zero,
                title: 'Gentle level adjustment',
                subtitle:
                    'Optional. Adjusts volume only; does not repair clipping or remove noise.',
                value: _adjustLevel,
                onChanged:
                    _foreground && _edit.frameCount >= _edit.minimumTrimFrames
                    ? (enabled) {
                        if (!_canAct) return;
                        _revokePreview();
                        setState(() => _adjustLevel = enabled);
                      }
                    : null,
              ),
              if (_quietSelection)
                Semantics(
                  liveRegion: true,
                  child: const Text(
                    'The selection is too quiet. Keep more of the recording.',
                  ),
                ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton(
                    onPressed: _changed && _foreground ? _use : null,
                    child: const Text('Use edited recording'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _WaveformPainter extends CustomPainter {
  const _WaveformPainter({
    required this.analysis,
    required this.frames,
    required this.start,
    required this.end,
    required this.cursor,
    required this.colors,
  });

  final VoiceReferenceAnalysis analysis;
  final int frames;
  final int start;
  final int end;
  final int? cursor;
  final ColorScheme colors;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint();
    final center = size.height / 2;
    double xAt(int frame) => size.width * frame / frames;
    double yAt(int level) => center - level / 32768 * (center - 8);
    canvas.drawRect(
      Offset.zero & size,
      paint..color = colors.surfaceContainerHigh,
    );
    paint.color = colors.tertiary.withValues(alpha: 0.22);
    for (final span in analysis.silences) {
      canvas.drawRect(
        Rect.fromLTRB(xAt(span.start), 0, xAt(span.end), size.height),
        paint,
      );
    }
    canvas.drawLine(
      Offset(0, center),
      Offset(size.width, center),
      paint..color = colors.outlineVariant,
    );
    final step = size.width / analysis.peaks.length;
    paint
      ..strokeWidth = math.max(1, step * 0.65)
      ..color = colors.onSurfaceVariant;
    for (var i = 0; i < analysis.peaks.length; i++) {
      final peak = analysis.peaks[i];
      final x = (i + 0.5) * step;
      final top = yAt(peak.high);
      canvas.drawLine(
        Offset(x, top),
        Offset(x, math.max(top + 1, yAt(peak.low))),
        paint,
      );
    }
    paint.color = colors.surface.withValues(alpha: 0.65);
    canvas.drawRect(Rect.fromLTRB(0, 0, xAt(start), size.height), paint);
    canvas.drawRect(Rect.fromLTRB(xAt(end), 0, size.width, size.height), paint);
    paint.color = colors.error;
    for (var i = 0; i < analysis.peaks.length; i++) {
      if (!analysis.peaks[i].clipped) continue;
      final x = (i + 0.5) * step;
      canvas.drawLine(Offset(x, 1), Offset(x, 7), paint);
    }
    paint
      ..color = colors.primary
      ..strokeWidth = 2;
    final inset = math.min(1.0, size.width / 2);
    for (final frame in [start, end]) {
      final x = xAt(frame).clamp(inset, size.width - inset);
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    final scrub = cursor;
    if (scrub != null) {
      final x = xAt(scrub);
      canvas.drawLine(
        Offset(x, 0),
        Offset(x, size.height),
        paint..color = colors.onSurface,
      );
    }
  }

  @override
  bool shouldRepaint(_WaveformPainter oldDelegate) =>
      analysis != oldDelegate.analysis ||
      start != oldDelegate.start ||
      end != oldDelegate.end ||
      cursor != oldDelegate.cursor ||
      colors != oldDelegate.colors;
}
