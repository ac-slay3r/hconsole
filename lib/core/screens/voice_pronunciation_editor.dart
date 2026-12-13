import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../design/hermes_design.dart';
import '../services/voice/local_voice_clone_synth.dart';
import '../services/voice/speech_renderer.dart';
import '../services/voice/voice_pronunciation.dart';
import '../services/voice/voice_pronunciation_store.dart';
import '../widgets/hermes_ui.dart'
    show HermesPrimaryButton, HermesSecondaryButton;

/// A one-shot audition of already rendered and rewritten speech. Never pass it
/// through a second dictionary or provider speech path. Null [profileId] means
/// the global draft: the caller supplies an available local voice without
/// selecting it. A non-null ID must audition that exact profile.
class VoicePronunciationPreview {
  VoicePronunciationPreview._(this.speech, this.profileId, this._ownsRoute);

  final String speech;
  final String? profileId;
  final bool Function() _ownsRoute;
  final _cancelled = Completer<void>();
  bool _finished = false;

  /// Check before dispatching audio and after each asynchronous preparation.
  bool get isCurrent => !_finished && !_cancelled.isCompleted && _ownsRoute();

  /// Completes when the caller must abandon playback for this request only.
  Future<void> get cancelled => _cancelled.future;

  void _cancel() {
    if (!_finished && !_cancelled.isCompleted) _cancelled.complete();
  }
}

/// Edits one local scope. The service-owned audition callback and store are
/// borrowed; this screen does not select a voice or change its playback policy.
class VoicePronunciationEditor extends StatefulWidget {
  const VoicePronunciationEditor({
    super.key,
    required this.store,
    this.profileId,
    this.profileName,
    this.playPreview,
  });

  final VoicePronunciationStore store;
  final String? profileId;
  final String? profileName;
  final Future<void> Function(VoicePronunciationPreview)? playPreview;

  @override
  State<VoicePronunciationEditor> createState() =>
      _VoicePronunciationEditorState();
}

class _DraftRule {
  _DraftRule([this.source = '', this.spoken = '']);

  String source;
  String spoken;
}

class _VoicePronunciationEditorState extends State<VoicePronunciationEditor>
    with WidgetsBindingObserver {
  final _rows = <_DraftRule>[];
  VoicePronunciationDictionary? _saved;
  VoicePronunciationPreview? _preview;
  ModalRoute<dynamic>? _route;
  String _sample = '';
  String? _status;
  bool _loading = true;
  bool _saving = false;

  bool get _isForeground => switch (WidgetsBinding.instance.lifecycleState) {
    null || AppLifecycleState.resumed => true,
    _ => false,
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    if (_route?.isCurrent == false) _cancelPreview();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    setState(() {
      // A modal route can remain current while the app loses the foreground.
      if (state != AppLifecycleState.resumed) _cancelPreview();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelPreview();
    super.dispose();
  }

  Future<void> _load() async {
    VoicePronunciationDictionary? snapshot;
    try {
      snapshot = await widget.store.load();
    } catch (_) {
      // Never show a private path or the underlying parser error.
    }
    if (!mounted) return;
    setState(() {
      _saved = snapshot;
      _loading = false;
      _rows
        ..clear()
        ..addAll([
          for (final rule
              in snapshot?.rulesFor(profileId: widget.profileId) ??
                  const <VoicePronunciationRule>[])
            _DraftRule(rule.source, rule.spoken),
        ]);
    });
  }

  VoicePronunciationDictionary _draft() => _saved!.withRules([
    for (final row in _rows) VoicePronunciationRule(row.source, row.spoken),
  ], profileId: widget.profileId);

  String _validation(
    Strings s,
    VoicePronunciationException error,
  ) => switch (error.problem) {
    VoicePronunciationProblem.duplicateSource => s.voicePronunciationDuplicate,
    VoicePronunciationProblem.scopeLimit ||
    VoicePronunciationProblem.profileLimit => s.voicePronunciationLimit,
    VoicePronunciationProblem.outputLimit => s.voicePronunciationSampleError,
    VoicePronunciationProblem.invalidField => s.voicePronunciationRuleError,
  };

  void _cancelPreview() {
    _preview?._cancel();
    _preview = null;
  }

  void _edit(VoidCallback update) => setState(() {
    _cancelPreview();
    _status = null;
    update();
  });

  Future<void> _save(Strings s) async {
    if (_saving || _saved == null) return;
    VoicePronunciationDictionary draft;
    try {
      draft = _draft();
    } on VoicePronunciationException catch (error) {
      setState(() => _status = _validation(s, error));
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _cancelPreview();
      _saving = true;
      _status = null;
    });
    var status = s.voicePronunciationSaved;
    try {
      _saved = await widget.store.replaceRules(
        draft.rulesFor(profileId: widget.profileId),
        profileId: widget.profileId,
      );
    } on VoicePronunciationException catch (error) {
      status = _validation(s, error);
    } catch (_) {
      status = s.voicePronunciationSaveError;
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      _status = status;
    });
  }

  Future<void> _play(Strings s) async {
    final playPreview = widget.playPreview;
    if (playPreview == null ||
        !_isForeground ||
        _preview != null ||
        _saving ||
        _saved == null ||
        _route?.isCurrent == false) {
      return;
    }
    String speech;
    try {
      final draft = _draft();
      final sample = _sample.trim();
      const limit = LocalVoiceCloneSynth.maxTextLength;
      if (_sample.length > limit) {
        throw const VoicePronunciationException(
          VoicePronunciationProblem.outputLimit,
        );
      }
      final rules = draft.rulesFor(profileId: widget.profileId);
      final rendered = sample.isEmpty
          ? (rules.isEmpty ? '' : rules.first.source)
          : const SpeechRenderer(
              language: 'en',
            ).render(sample).map((segment) => segment.text).join(' ');
      speech = draft.rewriteSpeech(
        rendered,
        profileId: widget.profileId,
        maxLength: limit,
      );
      if (speech.trim().isEmpty) {
        throw const VoicePronunciationException(
          VoicePronunciationProblem.outputLimit,
        );
      }
    } on VoicePronunciationException catch (error) {
      setState(() => _status = _validation(s, error));
      return;
    }
    FocusScope.of(context).unfocus();
    final request = VoicePronunciationPreview._(
      speech,
      widget.profileId,
      () => mounted && _isForeground && _route?.isCurrent != false,
    );
    setState(() {
      _preview = request;
      _status = null;
    });
    String? error;
    try {
      await playPreview(request);
    } catch (_) {
      error = s.voicePronunciationPreviewError;
    } finally {
      request._finished = true;
      if (mounted && identical(_preview, request)) {
        setState(() {
          _preview = null;
          if (_route?.isCurrent != false) _status = error;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = Strings.of(context);
    final profileId = widget.profileId;
    final profileName = widget.profileName;
    return PopScope<void>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _cancelPreview();
      },
      child: HermesPage(
        title: s.voicePronunciationTitle,
        listKey: const ValueKey('voice-pronunciation-list'),
        children: [
          Text(
            profileId == null
                ? s.voicePronunciationGlobal
                : profileName == null || profileName.isEmpty
                ? s.voicePronunciationScopeProfile
                : s.voicePronunciationProfile(profileName),
            style: HermesType.title,
          ),
          const SizedBox(height: 8),
          Text(s.voicePronunciationHelp),
          const SizedBox(height: 8),
          Text(
            profileId == null
                ? s.voicePronunciationGlobalHelp
                : s.voicePronunciationProfileHelp,
          ),
          const SizedBox(height: 16),
          if (_loading)
            Text(s.localCloneChecking)
          else if (_saved == null) ...[
            Text(s.voicePronunciationReadError),
            HermesSecondaryButton(
              label: s.commonRetry,
              onTap: () {
                setState(() => _loading = true);
                unawaited(_load());
              },
            ),
          ] else ...[
            for (final row in _rows)
              Padding(
                key: ObjectKey(row),
                padding: const EdgeInsets.only(bottom: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextFormField(
                      initialValue: row.source,
                      enabled: !_saving,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: s.voicePronunciationSource,
                      ),
                      onChanged: (value) => _edit(() => row.source = value),
                    ),
                    TextFormField(
                      initialValue: row.spoken,
                      enabled: !_saving,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: s.voicePronunciationSpoken,
                      ),
                      onChanged: (value) => _edit(() => row.spoken = value),
                    ),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: IconButton(
                        tooltip: s.voicePronunciationRemove,
                        icon: const Icon(Icons.delete_outline_rounded),
                        onPressed: _saving
                            ? null
                            : () => _edit(() => _rows.remove(row)),
                      ),
                    ),
                  ],
                ),
              ),
            HermesSecondaryButton(
              label: s.voicePronunciationAdd,
              icon: Icons.add_rounded,
              onTap:
                  _saving ||
                      _rows.length >=
                          VoicePronunciationDictionary.maxRulesPerScope
                  ? null
                  : () => _edit(() => _rows.add(_DraftRule())),
            ),
            const SizedBox(height: 16),
            if (widget.playPreview == null)
              Text(s.voicePronunciationPreviewUnavailable)
            else ...[
              Text(s.voicePronunciationPreviewHelp),
              TextFormField(
                initialValue: _sample,
                enabled: !_saving,
                decoration: InputDecoration(
                  labelText: s.voicePronunciationSample,
                  helperText: s.voicePronunciationSampleHint,
                  helperMaxLines: 2,
                ),
                onChanged: (value) => _edit(() => _sample = value),
              ),
              const SizedBox(height: 8),
              HermesSecondaryButton(
                label: _preview == null
                    ? s.voicePronunciationPlay
                    : s.localCloneStopPreview,
                icon: _preview == null
                    ? Icons.play_arrow_rounded
                    : Icons.stop_rounded,
                onTap: _saving || !_isForeground
                    ? null
                    : () {
                        if (_preview == null) {
                          unawaited(_play(s));
                        } else {
                          setState(_cancelPreview);
                        }
                      },
              ),
            ],
            const SizedBox(height: 8),
            HermesPrimaryButton(
              label: s.commonSave,
              onTap: _saving ? null : () => _save(s),
            ),
            if (_status case final status?) ...[
              const SizedBox(height: 8),
              Semantics(liveRegion: true, child: Text(status)),
            ],
          ],
        ],
      ),
    );
  }
}
