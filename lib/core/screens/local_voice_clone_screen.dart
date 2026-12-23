import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../design/hermes_design.dart';
import '../services/voice/local_voice_clone_controller.dart';
import '../services/voice/local_voice_clone_model.dart';
import '../services/voice/local_voice_clone_picker.dart';
import '../theme/app_theme.dart';
import '../widgets/hermes_ui.dart'
    show HermesPrimaryButton, HermesSecondaryButton;

/// Sets up one on-device voice without changing the other speech settings.
class LocalVoiceCloneScreen extends StatefulWidget {
  const LocalVoiceCloneScreen({
    super.key,
    required this.controller,
    this.pickWav,
  });

  final LocalVoiceCloneController controller;

  @visibleForTesting
  final Future<Uint8List?> Function()? pickWav;

  @override
  State<LocalVoiceCloneScreen> createState() => _LocalVoiceCloneScreenState();
}

enum _Action {
  refresh,
  download,
  record,
  finishRecording,
  pick,
  import,
  preview,
  stopPreview,
  save,
  remove,
  discard,
}

class _LocalVoiceCloneScreenState extends State<LocalVoiceCloneScreen>
    with WidgetsBindingObserver {
  LocalVoiceCloneController get _clone => widget.controller;
  _Action? _action;
  _Action _lastAction = _Action.refresh;
  String? _actionError;
  int _epoch = 0;
  bool _checking = true;
  bool _closed = false;
  bool _confirming = false;
  bool _discardedBackgroundCapture = false;

  bool get _isCurrent =>
      mounted && !_closed && ModalRoute.isCurrentOf(context) != false;
  bool get _busy => _checking || _action != null || _clone.isBusy;
  bool get _writing => switch (_action) {
    _Action.save || _Action.remove || _Action.discard => true,
    _ => false,
  };
  bool get _needsDiscard =>
      _clone.hasDraft ||
      _clone.isRecording ||
      switch (_action) {
        _Action.record ||
        _Action.finishRecording ||
        _Action.import ||
        _Action.preview ||
        _Action.stopPreview => true,
        _ => false,
      };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_closed) {
        if (_clone.isBusy && _clone.downloadProgress != null) {
          setState(() {
            _checking = false;
            _lastAction = _Action.download;
          });
          return;
        }
        final s = Strings.of(context);
        unawaited(
          _run(_Action.refresh, _clone.refresh, s.localCloneModelError),
        );
      }
    });
  }

  Future<bool> _run(
    _Action action,
    Future<void> Function() run,
    String failure, {
    bool interrupt = false,
  }) async {
    if (!_isCurrent || (_action != null && !interrupt)) return false;
    final epoch = ++_epoch;
    setState(() {
      _checking = false;
      _action = _lastAction = action;
      _actionError = null;
    });
    try {
      await run();
      return mounted && !_closed && epoch == _epoch && _clone.error == null;
    } catch (_) {
      if (mounted && !_closed && epoch == _epoch) {
        setState(() => _actionError = failure);
      }
      return false;
    } finally {
      if (mounted && !_closed && epoch == _epoch) {
        setState(() => _action = null);
      }
    }
  }

  Future<void> _import(Strings s) => _run(_Action.pick, () async {
    final epoch = _epoch;
    final wav = await (widget.pickWav ?? pickLocalVoiceCloneWav)();
    // The picker can finish after this route has left or been covered.
    if (wav == null || !_isCurrent || epoch != _epoch) return;
    setState(() => _action = _lastAction = _Action.import);
    await _clone.importWavBytes(wav);
  }, s.localCloneBadFile);

  Future<bool> _confirm({
    required String title,
    required String message,
    required String reject,
    required String accept,
  }) async {
    if (!_isCurrent || _confirming || _writing) return false;
    _confirming = true;
    try {
      return await showHermesDialog<bool>(
            context: context,
            title: title,
            message: message,
            actions: [
              HermesDialogAction(
                label: reject,
                value: false,
                style: HermesDialogActionStyle.cancel,
              ),
              HermesDialogAction(
                label: accept,
                value: true,
                style: HermesDialogActionStyle.destructive,
              ),
            ],
          ) ==
          true;
    } finally {
      _confirming = false;
    }
  }

  Future<void> _discard({required bool leave}) async {
    final s = Strings.of(context);
    final confirmed = await _confirm(
      title: s.localCloneDiscardTitle,
      message: s.localCloneDiscardMessage,
      reject: s.localCloneKeepEditing,
      accept: s.localCloneDiscard,
    );
    if (!confirmed || !_isCurrent) return;
    final cleared = await _run(
      _Action.discard,
      _clone.clearDraft,
      s.localCloneDiscardError,
      interrupt: true,
    );
    if (leave && cleared && mounted && _isCurrent && !_needsDiscard) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _remove(Strings s) async {
    final confirmed = await _confirm(
      title: s.localCloneRemoveTitle,
      message: s.localCloneRemoveMessage,
      reject: s.localCloneKeepVoice,
      accept: s.localCloneRemoveConfirm,
    );
    if (confirmed && _isCurrent && !_busy && _clone.hasSavedVoice) {
      await _run(_Action.remove, _clone.removeVoice, s.localCloneRemoveError);
    }
  }

  void _close() {
    if (_closed) return;
    final shouldClear = !_writing && _needsDiscard;
    _closed = true;
    ++_epoch;
    if (shouldClear) {
      final clone = _clone;
      // A replaced route cannot prompt. Fence its in-flight capture or preview
      // as well as cleaning up an already complete unsaved recording.
      scheduleMicrotask(() async {
        try {
          await clone.clearDraft();
        } catch (_) {
          // The app may also be disposing the controller.
        }
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _discardedBackgroundCapture = false;
    }
    if (_closed || _discardedBackgroundCapture) return;
    final backgrounded =
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached;
    final capturing =
        _clone.isRecording ||
        _action == _Action.record ||
        _action == _Action.finishRecording;
    if (backgrounded && capturing) {
      _discardedBackgroundCapture = true;
      // Clear controller state as well as native capture. An open document
      // chooser also backgrounds the app but is not a recording.
      unawaited(_clone.clearDraft().catchError((Object _) {}));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _close();
    super.dispose();
  }

  Widget _bodyText(String text) => Text(
    text,
    style: HermesType.body.copyWith(
      color: Theme.of(context).hermes.textSecondary,
    ),
  );

  Widget _status(
    String text, {
    HermesStatusTone tone = HermesStatusTone.neutral,
  }) => Semantics(
    liveRegion: true,
    child: HermesStatusText(label: text, tone: tone),
  );

  Widget? _errorFor(Set<_Action> actions) {
    if (_checking || _action != null || !actions.contains(_lastAction)) {
      return null;
    }
    final error = _actionError ?? _clone.error;
    if (error == null || error.isEmpty) return null;
    return Semantics(
      liveRegion: true,
      child: Text(
        error,
        style: HermesType.support.copyWith(
          color: Theme.of(context).hermes.error,
        ),
      ),
    );
  }

  Widget _bounded(Widget child) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 560),
      child: child,
    ),
  );

  Widget _section(String title, List<Widget> items) => _bounded(
    Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        HermesSectionHeader(title),
        for (var i = 0; i < items.length; i++) ...[
          if (i > 0) const SizedBox(height: HermesSpace.x2),
          items[i],
        ],
      ],
    ),
  );

  Widget _model(Strings s) {
    final checking = _checking || _action == _Action.refresh;
    final downloading =
        _action == _Action.download ||
        (!checking && !_clone.modelReady && _clone.isBusy && _action == null);
    final raw = _clone.downloadProgress;
    final progress = raw == null || !raw.isFinite ? null : raw.clamp(0.0, 1.0);
    final percent = progress == null
        ? null
        : '${MaterialLocalizations.of(context).formatDecimal((progress * 100).floor())}%';
    final error = _errorFor(const {_Action.refresh, _Action.download});
    final retryCheck = error != null && _lastAction == _Action.refresh;
    return _section(s.localCloneModel, [
      if (checking)
        _status(s.localCloneChecking)
      else if (downloading) ...[
        _status(
          progress == 1 ? s.localClonePreparing : s.localCloneDownloading,
        ),
        LinearProgressIndicator(value: progress, semanticsValue: percent),
        if (percent != null) ExcludeSemantics(child: Text(percent)),
      ] else if (_clone.modelReady)
        _status(s.localCloneReady, tone: HermesStatusTone.ok)
      else ...[
        _status(s.localCloneNotInstalled),
        _bodyText(
          s.localCloneDownloadSize(
            (LocalVoiceCloneModel.downloadBytes / 1000000).round(),
          ),
        ),
      ],
      ?error,
      if (!checking && !downloading && (retryCheck || !_clone.modelReady))
        HermesPrimaryButton(
          label: retryCheck
              ? s.localCloneCheckAgain
              : error == null
              ? s.localCloneDownload
              : s.localCloneRetry,
          icon: retryCheck ? Icons.refresh_rounded : Icons.download_outlined,
          onTap: _busy
              ? null
              : () => retryCheck
                    ? _run(
                        _Action.refresh,
                        _clone.refresh,
                        s.localCloneModelError,
                      )
                    : _run(
                        _Action.download,
                        _clone.installModel,
                        s.localCloneDownloadError,
                      ),
        ),
    ]);
  }

  Widget _sample(Strings s) {
    final actionStatus = switch (_action) {
      _Action.record => s.localCloneStarting,
      _Action.finishRecording => s.localCloneFinishing,
      _Action.import => s.localCloneImporting,
      _ => null,
    };
    return _section(s.localCloneSample, [
      ?_errorFor(const {
        _Action.record,
        _Action.finishRecording,
        _Action.pick,
        _Action.import,
        _Action.discard,
      }),
      if (actionStatus != null) _status(actionStatus),
      if (_clone.isRecording) ...[
        _status(s.localCloneRecording, tone: HermesStatusTone.warn),
        HermesSecondaryButton(
          label: s.localCloneStopRecording,
          icon: Icons.stop_rounded,
          onTap: _action != null
              ? null
              : () => _run(
                  _Action.finishRecording,
                  _clone.stopRecording,
                  s.localCloneRecordError,
                ),
        ),
      ] else if (_clone.hasDraft) ...[
        _status(s.localCloneSampleReady, tone: HermesStatusTone.ok),
        HermesSecondaryButton(
          label: s.localCloneDiscardRecording,
          icon: Icons.delete_outline_rounded,
          onTap: _busy ? null : () => _discard(leave: false),
        ),
      ] else ...[
        _bodyText(s.localCloneSampleHelp),
        if (_clone.hasSavedVoice) _bodyText(s.localCloneReplacement),
        HermesSecondaryButton(
          label: s.localCloneRecord,
          icon: Icons.mic_none_rounded,
          onTap: _busy
              ? null
              : () => _run(
                  _Action.record,
                  _clone.startRecording,
                  s.localCloneRecordError,
                ),
        ),
        HermesSecondaryButton(
          label: s.localCloneImport,
          icon: Icons.upload_file_outlined,
          onTap: _busy ? null : () => _import(s),
        ),
      ],
    ]);
  }

  Widget _preview(Strings s) => _section(s.localClonePreviewSection, [
    _bodyText(s.localClonePreviewSample),
    ?_errorFor(const {_Action.preview, _Action.stopPreview, _Action.save}),
    if (_action == _Action.preview || _action == _Action.stopPreview) ...[
      _status(s.localClonePreviewing),
      HermesSecondaryButton(
        label: s.localCloneStopPreview,
        icon: Icons.stop_rounded,
        onTap: _action == _Action.stopPreview
            ? null
            : () => _run(
                _Action.stopPreview,
                _clone.stopPreview,
                s.localClonePreviewError,
                interrupt: true,
              ),
      ),
    ] else
      HermesSecondaryButton(
        label: s.localClonePreview,
        icon: Icons.play_arrow_rounded,
        onTap: _busy
            ? null
            : () => _run(
                _Action.preview,
                () => _clone.preview(s.localClonePreviewSample),
                s.localClonePreviewError,
              ),
      ),
    if (!_clone.previewed) _bodyText(s.localClonePreviewFirst),
    if (_action == _Action.save) _status(s.localCloneSaving),
    HermesPrimaryButton(
      label: s.localCloneUse,
      icon: Icons.check_rounded,
      onTap: _busy || !_clone.previewed || _clone.isRemovalPending
          ? null
          : () => _run(_Action.save, _clone.useVoice, s.localCloneSaveError),
    ),
  ]);

  Widget _saved(Strings s) => _section(
    _clone.isRemovalPending ? s.localCloneRemove : s.localCloneSaved,
    [
      if (_clone.isRemovalPending)
        _status(s.localCloneRemoveError, tone: HermesStatusTone.warn)
      else if (_clone.isVoiceSelected && _clone.modelReady)
        _status(s.localCloneInUse, tone: HermesStatusTone.ok)
      else if (_clone.isVoiceSelected)
        _status(s.localCloneSavedNeedsModel, tone: HermesStatusTone.warn),
      if (!_clone.isRemovalPending) ?_errorFor(const {_Action.remove}),
      if (_action == _Action.remove) _status(s.localCloneRemoving),
      HermesSecondaryButton(
        label: s.localCloneRemove,
        icon: Icons.delete_outline_rounded,
        color: Theme.of(context).hermes.error,
        onTap: _busy || _needsDiscard ? null : () => _remove(s),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final s = Strings.of(context);
    return ListenableBuilder(
      listenable: _clone,
      builder: (context, _) => PopScope<void>(
        canPop: !_needsDiscard && !_writing,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) {
            _close();
          } else if (_needsDiscard && !_writing && !_confirming) {
            unawaited(_discard(leave: true));
          }
        },
        child: HermesPage(
          title: s.localCloneTitle,
          listKey: const ValueKey('local_voice_clone_scroll'),
          children: [
            _bounded(_bodyText(s.localClonePrivacy)),
            if (_clone.hasSavedVoice) _saved(s),
            _model(s),
            if (_clone.modelReady) _sample(s),
            if (_clone.modelReady && _clone.hasDraft && !_clone.isRecording)
              _preview(s),
          ],
        ),
      ),
    );
  }
}
