import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/voice/device_voice_profile_studio.dart';
import '../services/voice/local_voice_profile.dart';
import '../services/voice/local_voice_profile_audio.dart';

/// A memory-only snapshot. Editing the original buffer cannot change a take.
final class VoiceAuditionSample {
  VoiceAuditionSample({
    required Uint8List reference,
    required this.transcript,
    required this.tuning,
  }) : _reference = Uint8List.fromList(reference).asUnmodifiableView();

  final Uint8List _reference;
  final String transcript;
  final VoiceProfileTuning tuning;
}

/// Compares the saved voice with an optional editor draft. Use [route] so
/// covering or popping the screen synchronously revokes its audio work.
final class VoiceStudioAuditionScreen extends StatefulWidget {
  const VoiceStudioAuditionScreen._({
    required this.studio,
    required this.saved,
    required this.draft,
    required this.initialText,
    required this.onDraftPlayed,
  });

  final VoiceProfileStudio studio;
  final FutureOr<VoiceAuditionSample> Function() saved;
  final VoiceAuditionSample? draft;
  final String? initialText;
  final VoidCallback? onDraftPlayed;

  /// The caller supplies the draft's exact current reference, transcript and
  /// tuning. [saved] is a read-only loader, invoked on the first Generate tap
  /// (not on open). Neither snapshot is selected or saved by this route.
  static MaterialPageRoute<void> route({
    required VoiceProfileStudio studio,
    required FutureOr<VoiceAuditionSample> Function() saved,
    VoiceAuditionSample? draft,
    String? initialText,
    VoidCallback? onDraftPlayed,
  }) => _AuditionRoute(
    builder: (_) => VoiceStudioAuditionScreen._(
      studio: studio,
      saved: saved,
      draft: draft,
      initialText: initialText,
      onDraftPlayed: onDraftPlayed,
    ),
  );

  static const maxTextLength = 480;

  /// Bounds UTF-16 length without splitting a surrogate pair. Chat passes an
  /// explicit public final answer, never the visible or narrated projection.
  static String boundedText(String text) {
    final clean = text.replaceAll('\u0000', '').trim();
    if (clean.length <= maxTextLength) return clean;
    final end = clean.codeUnitAt(maxTextLength - 1) & 0xfc00 == 0xd800
        ? maxTextLength - 1
        : maxTextLength;
    return clean.substring(0, end).trimRight();
  }

  @override
  State<VoiceStudioAuditionScreen> createState() => _AuditionState();
}

class _AuditionRoute extends MaterialPageRoute<void> {
  _AuditionRoute({required super.builder});

  VoidCallback? revoke;

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    if (nextRoute != null) revoke?.call();
    super.didChangeNext(nextRoute);
  }

  @override
  void didComplete(void result) {
    revoke?.call();
    super.didComplete(result);
  }
}

const _examples = {
  'Short reply': 'Yes, I can take care of that.',
  'Question': 'Would you rather leave now, or wait until the rain stops?',
  'Paragraph':
      'The library opens at nine. If you arrive early, there is a café across '
      'the street. I will meet you by the front door after I pick up the books.',
  'Names & numbers':
      'Ask Niamh O’Connor and José Jiménez to meet at 8:45 on March 12. '
      r'The total is $47.06, and the reference number is 2,519.',
};

enum _Work { generate, play }

class _AuditionState extends State<VoiceStudioAuditionScreen>
    with WidgetsBindingObserver {
  final _binding = WidgetsBinding.instance;
  late final TextEditingController _text;
  late bool _foreground;
  _AuditionRoute? _route;
  VoiceAuditionSample? _saved;
  VoiceProfilePreview? _savedAudio;
  VoiceProfilePreview? _draftAudio;
  String? _error;
  _Work? _work;
  bool _studioWork = false;
  int _epoch = 0;

  bool get _current => mounted && _foreground && _route?.isCurrent == true;
  bool _owns(int epoch) => _current && _epoch == epoch;

  @override
  void initState() {
    super.initState();
    _foreground = _binding.lifecycleState == AppLifecycleState.resumed;
    _text = TextEditingController(
      text: VoiceStudioAuditionScreen.boundedText(
        widget.initialText ?? _examples.values.first,
      ),
    );
    _binding.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route is _AuditionRoute) {
      _route = route;
      route.revoke = _revoke;
    }
  }

  @override
  void dispose() {
    _route?.revoke = null;
    _revoke(refresh: false);
    _binding.removeObserver(this);
    _text.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) _revoke();
    if (mounted) setState(() {});
  }

  void _revoke({bool refresh = true}) {
    _epoch++;
    final hadWork = _work != null;
    _work = null;
    if (_studioWork) {
      _studioWork = false;
      unawaited(_stopStudio());
    }
    // Route callbacks can run while Navigator is updating its history.
    if (refresh && hadWork) {
      scheduleMicrotask(() {
        if (mounted) setState(() {});
      });
    }
  }

  Future<void> _stopStudio() async {
    try {
      await widget.studio.stop();
    } catch (_) {
      // The route lease is already retired. Do not expose internal errors.
    }
  }

  void _textChanged() {
    _revoke();
    setState(() {
      _savedAudio = _draftAudio = null;
      _error = null;
    });
  }

  int _begin(_Work work) {
    setState(() {
      _error = null;
      _work = work;
    });
    return ++_epoch;
  }

  void _finish(int epoch) {
    if (!_owns(epoch)) return;
    _studioWork = false;
    setState(() => _work = null);
  }

  Future<void> _generate() async {
    final text = VoiceStudioAuditionScreen.boundedText(_text.text);
    if (!_current || _work != null || text.isEmpty) return;
    final epoch = _begin(_Work.generate);
    _savedAudio = _draftAudio = null;
    try {
      final saved = _saved ?? await widget.saved();
      if (!_owns(epoch)) return;
      _saved = saved;
      final savedAudio = await _synthesize(saved, text);
      if (!_owns(epoch)) return;
      final draft = widget.draft;
      final draftAudio = draft == null ? null : await _synthesize(draft, text);
      if (!_owns(epoch)) return;
      _savedAudio = savedAudio;
      _draftAudio = draftAudio;
    } catch (_) {
      if (_owns(epoch)) _error = 'Could not generate the local sample.';
    } finally {
      _finish(epoch);
    }
  }

  Future<VoiceProfilePreview> _synthesize(
    VoiceAuditionSample sample,
    String text,
  ) async {
    _studioWork = true;
    final result = await widget.studio.compare(
      reference: sample._reference,
      referenceTranscript: sample.transcript,
      text: text,
      tuning: sample.tuning,
    );
    return result.tuned;
  }

  Future<void> _play(VoiceProfilePreview clip) async {
    if (!_current ||
        _work != null ||
        (!identical(clip, _savedAudio) && !identical(clip, _draftAudio))) {
      return;
    }
    final epoch = _begin(_Work.play);
    try {
      var wav = clip.wav;
      final other = identical(clip, _savedAudio) ? _draftAudio : _savedAudio;
      final level = clip.metrics.levelDbfs;
      final target = other?.metrics.levelDbfs;
      var attenuation = target != null && target.isFinite && level.isFinite
          ? (target - level).clamp(-96.0, 0.0)
          : 0.0;
      // The shared player accepts one bounded adjustment. For larger gaps,
      // apply extra gain steps to a temporary copy before handing it over.
      const minGain = VoiceProfileTuning.minOutputDb;
      while (attenuation < minGain) {
        wav = await LocalVoiceProfileAudio.tune(
          wav,
          const VoiceProfileTuning(outputDb: minGain),
        );
        if (!_owns(epoch)) return;
        attenuation -= minGain;
      }
      _studioWork = true;
      final studio = widget.studio;
      if (studio is! VoiceProfileAuditionPlayback) {
        // A legacy listener can play samples, but cannot authorize a save.
        await studio.play(wav, attenuationDb: attenuation);
        return;
      }
      final completed = await (studio as VoiceProfileAuditionPlayback)
          .playToCompletion(wav, attenuationDb: attenuation);
      if (!_owns(epoch)) return;
      if (!completed) {
        _error = 'Could not play the local sample.';
      } else if ((widget.draft == null || identical(clip, _draftAudio))) {
        widget.onDraftPlayed?.call();
      }
    } catch (_) {
      if (_owns(epoch)) _error = 'Could not play the local sample.';
    } finally {
      _finish(epoch);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _work != null;
    final canStart = _current && !busy;
    final draft = widget.draft;
    return Scaffold(
      appBar: AppBar(title: const Text('Voice audition')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            draft == null
                ? 'Try this voice on this device. Preview text is not saved.'
                : 'Compare the saved voice and this draft with the same text. '
                      'Playback volume is matched without changing either voice.',
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            children: [
              for (final example in _examples.entries)
                ActionChip(
                  label: Text(example.key),
                  onPressed: canStart
                      ? () {
                          _text.text = example.value;
                          _textChanged();
                        }
                      : null,
                ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _text,
            enabled: canStart,
            minLines: 3,
            maxLines: 5,
            maxLength: VoiceStudioAuditionScreen.maxTextLength,
            inputFormatters: [
              TextInputFormatter.withFunction(
                (previous, next) =>
                    next.text.length <=
                            VoiceStudioAuditionScreen.maxTextLength &&
                        !next.text.contains('\u0000')
                    ? next
                    : previous,
              ),
            ],
            onChanged: (_) => _textChanged(),
            decoration: const InputDecoration(
              labelText: 'Preview text',
              border: OutlineInputBorder(),
            ),
          ),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                onPressed: canStart && _text.text.trim().isNotEmpty
                    ? _generate
                    : null,
                child: Text(
                  draft == null ? 'Generate sample' : 'Generate samples',
                ),
              ),
              if (busy)
                OutlinedButton(onPressed: _revoke, child: const Text('Stop')),
            ],
          ),
          if (_work == _Work.generate)
            const LinearProgressIndicator(
              semanticsLabel: 'Generating local audio',
            ),
          if (_error case final message?) Text(message),
          Wrap(
            spacing: 8,
            children: [
              if (_savedAudio case final clip?)
                OutlinedButton.icon(
                  onPressed: canStart ? () => _play(clip) : null,
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('Play saved'),
                ),
              if (_draftAudio case final clip?)
                OutlinedButton.icon(
                  onPressed: canStart ? () => _play(clip) : null,
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('Play draft'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
