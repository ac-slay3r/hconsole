import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../l10n/app_localizations.dart';
import '../design/hermes_design.dart';
import '../services/voice/local_voice_clone_controller.dart';
import '../services/voice/local_voice_clone_model.dart';
import '../services/voice/local_voice_clone_picker.dart';
import '../services/voice/local_voice_clone_sample.dart';
import '../services/voice/local_voice_profile.dart';
import '../services/voice/voice_service.dart';
import '../theme/app_theme.dart';
import '../widgets/hermes_ui.dart'
    show
        HermesCard,
        HermesPrimaryButton,
        HermesSecondaryButton,
        HermesSwitchTile;

/// A device-local library for manual Chat Read Aloud voices. Settings and Chat
/// can share this route by passing the same service-owned [studio] and
/// [cloneController]. The route does not dispose either dependency.
class LocalVoiceProfilesScreen extends StatefulWidget {
  const LocalVoiceProfilesScreen({
    super.key,
    required this.studio,
    this.cloneController,
    this.replyVoice,
    this.pickWav,
  });

  final VoiceProfileStudio studio;
  final LocalVoiceCloneController? cloneController;
  final VoiceService? replyVoice;
  final Future<Uint8List?> Function()? pickWav;

  @override
  State<LocalVoiceProfilesScreen> createState() =>
      _LocalVoiceProfilesScreenState();
}

enum _ModelWork { check, install }

class _LocalVoiceProfilesScreenState extends State<LocalVoiceProfilesScreen> {
  VoiceProfileStudio get _studio => widget.studio;
  LocalVoiceCloneController? get _clone => widget.cloneController;
  bool _busy = true;
  bool _ready = false;
  bool _fallbackModelReady = false;
  bool _modelChecked = false;
  bool _deferredModelCheck = false;
  bool _observedDownload = false;
  bool _legacyRemovalFailed = false;
  bool _replyPreferenceBusy = false;
  bool _replyPreferenceFailed = false;
  _ModelWork? _modelWork;
  _ModelWork? _failedModelWork;
  String? _error;
  List<LocalVoiceProfile> _profiles = const [];

  bool get _model => _clone == null
      ? _fallbackModelReady
      : _modelChecked && _failedModelWork == null && _clone!.modelReady;
  bool get _actionsBusy =>
      _busy || _modelWork != null || (_clone?.isBusy ?? false);
  bool get _current => mounted && ModalRoute.isCurrentOf(context) == true;

  @override
  void initState() {
    super.initState();
    _clone?.addListener(_cloneChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_refresh());
      if (_clone case final clone?) {
        if (clone.downloadProgress != null) {
          // The shared controller may still be downloading from an earlier visit.
          _cloneChanged();
        } else if (clone.isBusy) {
          _deferredModelCheck = true;
        } else {
          unawaited(_runModel(_ModelWork.check));
        }
      }
    });
  }

  void _cloneChanged() {
    final clone = _clone!;
    final check = _deferredModelCheck && !clone.isBusy;
    setState(() {
      if (clone.downloadProgress != null) {
        _modelChecked = true;
        _observedDownload = true;
      } else if (_observedDownload && !clone.isBusy) {
        _observedDownload = false;
        _failedModelWork = clone.error == null ? null : _ModelWork.install;
      }
    });
    if (check) {
      _deferredModelCheck = false;
      scheduleMicrotask(() {
        if (mounted) unawaited(_runModel(_ModelWork.check));
      });
    }
  }

  @override
  void dispose() {
    _clone?.removeListener(_cloneChanged);
    super.dispose();
  }

  Future<void> _runModel(_ModelWork work) async {
    final clone = _clone!;
    if (!mounted || (work == _ModelWork.install && !_current)) return;
    if (_modelWork != null || clone.isBusy) return;
    setState(() => _modelWork = work);
    try {
      switch (work) {
        case _ModelWork.check:
          await clone.refresh();
        case _ModelWork.install:
          await clone.installModel();
      }
    } finally {
      if (mounted) {
        setState(() {
          _modelChecked = true;
          _modelWork = null;
          _failedModelWork = clone.error == null ? null : work;
        });
      }
    }
  }

  Future<void> _readLibrary() async {
    final profiles = await _studio.listProfiles();
    final fallbackReady = _clone == null && await _studio.modelInstalled();
    if (!mounted) return;
    setState(() {
      _profiles = profiles;
      _fallbackModelReady = fallbackReady;
      _ready = true;
    });
  }

  Future<void> _refresh() =>
      _run(_readLibrary, Strings.of(context).localVoiceProfilesLibraryError);

  Future<void> _run(Future<void> Function() action, String failure) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) setState(() => _error = failure);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _change(Future<void> Function() action) async {
    if (_actionsBusy || !_current) return;
    await _run(action, Strings.of(context).localVoiceProfilesActionError);
    if (mounted && _error == null) await _refresh();
  }

  Future<void> _restorePreviousVoice() async {
    if (_busy || !_current || _studio.activeProfileId == null) return;
    // Restoring the previous route does not require an installed model.
    await _run(
      _studio.usePreviousVoice,
      Strings.of(context).localVoiceProfilesActionError,
    );
    if (mounted && _error == null) await _refresh();
  }

  Future<void> _edit([LocalVoiceProfile? profile]) async {
    if (_actionsBusy || !_current || (profile == null && !_model)) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => _ProfileEditor(
          studio: _studio,
          profile: profile,
          model: _model,
          canImportLegacy:
              _clone?.hasSavedVoice != false &&
              _clone?.isRemovalPending != true,
          pickWav: widget.pickWav ?? pickLocalVoiceCloneWav,
        ),
      ),
    );
    if (mounted) await _refresh();
  }

  Future<void> _duplicate(LocalVoiceProfile profile, Strings s) =>
      _change(() async {
        final reference = await _studio.loadReference(profile.id);
        await _studio.createProfile(
          name: s.localVoiceProfilesCopyName(profile.name),
          transcript: profile.transcript,
          reference: Uint8List.fromList(reference),
          tuning: profile.tuning,
        );
      });

  Future<void> _delete(LocalVoiceProfile profile, Strings s) async {
    if (_actionsBusy || !_current || _studio.activeProfileId == profile.id) {
      return;
    }
    final confirmed = await showHermesDialog<bool>(
      context: context,
      title: s.localVoiceProfilesDeleteTitle(profile.name),
      message: s.localVoiceProfilesDeleteHelp,
      actions: [
        HermesDialogAction(
          label: s.commonCancel,
          value: false,
          style: HermesDialogActionStyle.cancel,
        ),
        HermesDialogAction(
          label: s.localVoiceProfilesDelete,
          value: true,
          style: HermesDialogActionStyle.destructive,
        ),
      ],
    );
    if (!mounted ||
        confirmed != true ||
        _studio.activeProfileId == profile.id) {
      return;
    }
    await _change(() => _studio.deleteProfile(profile.id));
  }

  Future<void> _removeLegacy(Strings s, LocalVoiceCloneController clone) async {
    if (!_current || _actionsBusy || !clone.hasSavedVoice) return;
    final confirmed = await showHermesDialog<bool>(
      context: context,
      title: s.myVoicesRemoveLegacyTitle,
      message: s.myVoicesRemoveLegacyHelp,
      actions: [
        HermesDialogAction(
          label: s.localCloneKeepVoice,
          value: false,
          style: HermesDialogActionStyle.cancel,
        ),
        HermesDialogAction(
          label: s.myVoicesRemoveLegacy,
          value: true,
          style: HermesDialogActionStyle.destructive,
        ),
      ],
    );
    if (confirmed != true ||
        !_current ||
        _actionsBusy ||
        !clone.hasSavedVoice) {
      return;
    }
    setState(() => _legacyRemovalFailed = false);
    await clone.removeVoice();
    if (mounted) setState(() => _legacyRemovalFailed = clone.error != null);
  }

  Widget _legacyCard(Strings s, LocalVoiceCloneController clone) => HermesCard(
    child: _group([
      Text(s.localCloneTitle, style: HermesType.title),
      if (_legacyRemovalFailed || clone.isRemovalPending)
        _status(s.localCloneRemoveError, tone: HermesStatusTone.warn)
      else if (clone.isVoiceSelected && _model)
        _status(s.localCloneInUse, tone: HermesStatusTone.ok)
      else if (clone.isVoiceSelected)
        _status(s.localCloneSavedNeedsModel, tone: HermesStatusTone.warn)
      else
        _status(s.localCloneSaved),
      HermesSecondaryButton(
        label: s.myVoicesRemoveLegacy,
        icon: Icons.delete_outline_rounded,
        color: Theme.of(context).hermes.error,
        onTap: _actionsBusy || !clone.hasSavedVoice
            ? null
            : () => _removeLegacy(s, clone),
      ),
    ]),
  );

  Widget _modelCard(Strings s, LocalVoiceCloneController clone) {
    final progress = clone.downloadProgress;
    final installing = progress != null || _modelWork == _ModelWork.install;
    final checking =
        !installing && (!_modelChecked || _modelWork == _ModelWork.check);
    final failed = !installing && !checking && _failedModelWork != null;
    final failedCheck = failed && _failedModelWork == _ModelWork.check;
    final cancelled = !installing && !checking && clone.modelInstallCancelled;
    final percent = progress == null
        ? null
        : '${MaterialLocalizations.of(context).formatDecimal((progress * 100).floor())}%';
    return HermesCard(
      child: _group([
        Text(s.myVoicesModelTitle, style: HermesType.title),
        if (checking)
          _status(s.localCloneChecking)
        else if (clone.isCancellingModelInstall)
          _status(s.myVoicesModelCancelling)
        else if (installing) ...[
          // The downloader reserves the last 10% for verified installation.
          _status(
            (progress ?? 0) >= .9
                ? s.localClonePreparing
                : s.localCloneDownloading,
          ),
          LinearProgressIndicator(value: progress, semanticsValue: percent),
          if (percent != null) ExcludeSemantics(child: Text(percent)),
          if (clone.canCancelModelInstall)
            HermesSecondaryButton(
              label: s.myVoicesCancelModel,
              onTap: () {
                if (_current) clone.cancelModelInstall();
              },
            ),
        ] else if (_model)
          _status(s.localCloneReady, tone: HermesStatusTone.ok)
        else ...[
          _status(s.localCloneNotInstalled),
          _support(
            context,
            s.localCloneDownloadSize(
              (LocalVoiceCloneModel.downloadBytes / 1000000).round(),
            ),
          ),
        ],
        if (failed)
          _status(
            failedCheck ? s.localCloneModelError : s.localCloneDownloadError,
            tone: HermesStatusTone.warn,
          )
        else if (cancelled)
          _status(s.myVoicesModelCancelled),
        if (!checking && !installing && (!_model || failedCheck))
          HermesPrimaryButton(
            label: failedCheck
                ? s.localCloneCheckAgain
                : failed || cancelled
                ? s.localCloneRetry
                : s.localCloneDownload,
            icon: failedCheck ? Icons.refresh_rounded : Icons.download_outlined,
            onTap: clone.isBusy
                ? null
                : () => _runModel(
                    failedCheck ? _ModelWork.check : _ModelWork.install,
                  ),
          ),
      ]),
    );
  }

  Future<void> _setReplyPreference({
    required bool live,
    required bool enabled,
  }) async {
    final voice = widget.replyVoice;
    if (voice == null || !_current || _replyPreferenceBusy) return;
    if (enabled &&
        (_studio.activeProfileId == null ||
            (live && !voice.localProfileLiveVoiceSupported))) {
      return;
    }
    setState(() {
      _replyPreferenceBusy = true;
      _replyPreferenceFailed = false;
    });
    var acknowledged = false;
    try {
      acknowledged = await (live
          ? voice.setUseLocalProfileForLiveVoice(enabled)
          : voice.setUseLocalProfileForAutoRead(enabled));
    } catch (_) {
      // Keep the last acknowledged setting and show a generic failure.
    } finally {
      if (mounted) {
        setState(() {
          _replyPreferenceBusy = false;
          _replyPreferenceFailed = !acknowledged;
        });
      }
    }
  }

  Widget _replyPlaybackCard(Strings s, VoiceService voice, String? profile) {
    final auto = voice.useLocalProfileForAutoRead;
    final live = voice.useLocalProfileForLiveVoice;
    final supported = voice.localProfileLiveVoiceSupported;
    return HermesCard(
      child: Material(
        type: MaterialType.transparency,
        child: _group([
          Text(s.myVoicesPlaybackTitle, style: HermesType.title),
          if (profile == null) _support(context, s.myVoicesPlaybackSelectFirst),
          HermesSwitchTile(
            controlKey: const ValueKey('my-voices-auto-read'),
            title: s.myVoicesAutoReadTitle,
            subtitle: s.myVoicesAutoReadHelp,
            value: auto,
            onChanged: !_replyPreferenceBusy && (profile != null || auto)
                ? (enabled) => unawaited(
                    _setReplyPreference(live: false, enabled: enabled),
                  )
                : null,
          ),
          HermesSwitchTile(
            controlKey: const ValueKey('my-voices-live-voice'),
            title: s.myVoicesLiveVoiceTitle,
            subtitle: s.myVoicesLiveVoiceHelp,
            value: live,
            onChanged:
                !_replyPreferenceBusy &&
                    ((profile != null && supported) || live)
                ? (enabled) => unawaited(
                    _setReplyPreference(live: true, enabled: enabled),
                  )
                : null,
          ),
          if (!supported) _status(s.myVoicesLiveVoiceUnavailable),
          if (_replyPreferenceFailed)
            _status(
              s.localVoiceProfilesActionError,
              tone: HermesStatusTone.warn,
            ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = Strings.of(context);
    final active = _studio.activeProfileId;
    return HermesPage(
      title: s.localCloneMyVoices,
      listKey: const ValueKey('voice-profiles-library'),
      children: [
        _inset(_support(context, s.myVoicesPrivacy)),
        if (_clone case final clone?) _inset(_modelCard(s, clone)),
        if (widget.replyVoice case final voice?)
          _inset(_replyPlaybackCard(s, voice, active)),
        if (_busy) _inset(const LinearProgressIndicator()),
        if (_error case final error?) ...[
          _inset(_status(error, tone: HermesStatusTone.warn)),
          _inset(
            HermesSecondaryButton(
              label: s.commonRetry,
              onTap: _busy ? null : _refresh,
            ),
          ),
        ],
        if (_ready) ...[
          if (_clone == null && !_model)
            _inset(_support(context, s.localCloneNotInstalled)),
          _inset(
            HermesPrimaryButton(
              label: s.localVoiceProfilesNew,
              icon: Icons.add,
              onTap: _actionsBusy || !_model ? null : _edit,
            ),
          ),
          if (_profiles.isEmpty)
            _inset(_support(context, s.localVoiceProfilesEmpty)),
        ],
        if (active != null)
          _inset(
            HermesSecondaryButton(
              label: s.localVoiceProfilesPrevious,
              icon: Icons.undo_rounded,
              onTap: _busy ? null : _restorePreviousVoice,
            ),
          ),
        if (_clone case final clone?
            when clone.hasSavedVoice || clone.isRemovalPending)
          _inset(_legacyCard(s, clone)),
        if (_ready)
          for (final profile in _profiles)
            _inset(
              HermesCard(
                key: ValueKey(profile.id),
                child: _group([
                  Text(profile.name, style: HermesType.title),
                  if (active == profile.id)
                    _status(
                      s.localVoiceProfilesActive,
                      tone: HermesStatusTone.ok,
                    ),
                  HermesSecondaryButton(
                    label: s.localVoiceProfilesEdit,
                    icon: Icons.edit_outlined,
                    onTap: _actionsBusy ? null : () => _edit(profile),
                  ),
                  if (active != profile.id)
                    HermesSecondaryButton(
                      label: s.localCloneUse,
                      icon: Icons.check_rounded,
                      onTap: _actionsBusy || !_model
                          ? null
                          : () => _change(() => _studio.useProfile(profile.id)),
                    ),
                  HermesSecondaryButton(
                    label: s.localVoiceProfilesDuplicate,
                    icon: Icons.copy_outlined,
                    onTap: _actionsBusy ? null : () => _duplicate(profile, s),
                  ),
                  HermesSecondaryButton(
                    label: s.localVoiceProfilesDelete,
                    icon: Icons.delete_outline_rounded,
                    color: Theme.of(context).hermes.error,
                    onTap: _actionsBusy || active == profile.id
                        ? null
                        : () => _delete(profile, s),
                  ),
                  if (active == profile.id)
                    _support(context, s.localVoiceProfilesActiveDeleteHelp),
                ]),
              ),
            ),
      ],
    );
  }
}

Widget _inset(Widget child) => Padding(
  padding: const EdgeInsets.only(bottom: HermesSpace.x2),
  child: Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 560),
      child: SizedBox(width: double.infinity, child: child),
    ),
  ),
);

Widget _group(List<Widget> children) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  spacing: HermesSpace.x2,
  children: children,
);

Widget _support(BuildContext context, String text) => Text(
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

class _ProfileEditor extends StatefulWidget {
  const _ProfileEditor({
    required this.studio,
    required this.profile,
    required this.model,
    required this.canImportLegacy,
    required this.pickWav,
  });

  final VoiceProfileStudio studio;
  final LocalVoiceProfile? profile;
  final bool model;
  final bool canImportLegacy;
  final Future<Uint8List?> Function() pickWav;

  @override
  State<_ProfileEditor> createState() => _ProfileEditorState();
}

enum _EditorWork {
  load,
  record,
  finish,
  pick,
  copy,
  compare,
  play,
  stop,
  write,
}

class _ProfileEditorState extends State<_ProfileEditor>
    with WidgetsBindingObserver {
  VoiceProfileStudio get _studio => widget.studio;
  late final _name = TextEditingController(text: widget.profile?.name);
  late final _transcript = TextEditingController(
    text: widget.profile?.transcript,
  );
  final _audition = TextEditingController();
  late LocalVoiceProfile? _saved = widget.profile;
  late VoiceProfileTuning _tuning =
      widget.profile?.tuning ?? const VoiceProfileTuning();
  Uint8List? _reference;
  VoiceProfileComparison? _comparison;
  _EditorWork? _work;
  _EditorWork? _lastWork;
  String? _error;
  String? _notice;
  bool _recording = false;
  bool _playRequested = false;
  bool _matchPreviewLevels = false;
  bool _recordedReference = false;
  bool _foreground = true;
  bool _closed = false;
  int _epoch = 0;

  bool get _current =>
      mounted && !_closed && ModalRoute.isCurrentOf(context) == true;
  bool get _idle => _foreground && _work == null && !_recording;
  bool get _active => _saved != null && _studio.activeProfileId == _saved!.id;
  bool get _tuningChanged => _saved?.tuning != _tuning;
  bool get _metadataChanged =>
      _name.text.trim() != _saved?.name ||
      _transcript.text.trim() != _saved?.transcript;
  bool get _hasComparison => _comparison != null;
  bool get _media =>
      _recording ||
      _playRequested ||
      switch (_work) {
        _EditorWork.record ||
        _EditorWork.finish ||
        _EditorWork.compare ||
        _EditorWork.play ||
        _EditorWork.stop => true,
        _ => false,
      };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_current) return;
      _audition.text = _transcript.text.trim().isNotEmpty
          ? _transcript.text.trim()
          : Strings.of(context).localClonePreviewSample;
      if (_saved != null) unawaited(_load());
    });
  }

  Future<void> _run<T>(
    _EditorWork work,
    Future<T> Function() action,
    void Function(T) commit,
    String failure,
  ) async {
    if (!_current || !_foreground || _work != null) return;
    final epoch = ++_epoch;
    setState(() {
      _lastWork = _work = work;
      _error = null;
      _notice = null;
    });
    try {
      if (_playRequested) {
        await _studio.stop();
        if (!_current || !_foreground || epoch != _epoch) return;
        _playRequested = false;
      }
      final result = await action();
      if (_current && epoch == _epoch) setState(() => commit(result));
    } catch (_) {
      if (_current && epoch == _epoch) setState(() => _error = failure);
    } finally {
      if (mounted && !_closed && epoch == _epoch) setState(() => _work = null);
    }
  }

  Future<void> _load() => _run(
    _EditorWork.load,
    () => _studio.loadReference(_saved!.id),
    (reference) => _reference = _snapshot(reference),
    Strings.of(context).localVoiceProfilesReferenceError,
  );

  Uint8List _snapshot(Uint8List wav) =>
      Uint8List.fromList(wav).asUnmodifiableView();

  void _setReference(Uint8List wav, {bool recorded = false}) {
    _reference = _snapshot(wav);
    _recordedReference = recorded;
    _transcript.clear();
    _comparison = null;
  }

  Future<void> _pick(Strings s) => _run(
    _EditorWork.pick,
    () async {
      final wav = await widget.pickWav();
      return wav == null ? null : LocalVoiceCloneSample.canonicalWav(wav);
    },
    (wav) {
      if (wav != null) _setReference(wav);
    },
    s.localCloneBadFile,
  );

  Future<void> _copy(Strings s) =>
      _run(_EditorWork.copy, _studio.loadExistingCloneReference, (wav) {
        if (wav == null) {
          _notice = s.localVoiceProfilesNoClone;
        } else {
          _setReference(wav);
        }
      }, s.localVoiceProfilesReferenceError);

  Future<void> _start(Strings s) => _run(
    _EditorWork.record,
    _studio.startRecording,
    (_) => _recording = true,
    s.localCloneRecordError,
  );

  Future<void> _finish(Strings s) {
    setState(() => _recording = false);
    return _run(_EditorWork.finish, _studio.stopRecording, (wav) {
      if (wav == null) {
        _error = s.localCloneRecordError;
      } else {
        _setReference(wav, recorded: true);
      }
    }, s.localCloneRecordError);
  }

  Future<void> _cleanup({required bool recording}) async {
    await Future.wait([
      if (recording) Future<void>.sync(_studio.cancelRecording),
      Future<void>.sync(_studio.stop),
    ]);
  }

  Future<void> _interrupt({bool invalidate = false}) async {
    if (_work == _EditorWork.stop) {
      if (invalidate) setState(() => _comparison = null);
      return;
    }
    final capture =
        _recording ||
        _work == _EditorWork.record ||
        _work == _EditorWork.finish;
    final failure = Strings.of(context).localVoiceProfilesStopError;
    final epoch = ++_epoch;
    setState(() {
      _recording = false;
      _work = _EditorWork.stop;
      _lastWork = capture ? _EditorWork.record : _EditorWork.stop;
      if (invalidate) _comparison = null;
    });
    try {
      await _cleanup(recording: capture);
      if (epoch == _epoch) _playRequested = false;
    } catch (_) {
      if (mounted && !_closed && epoch == _epoch) {
        setState(() => _error = failure);
      }
    } finally {
      if (mounted && !_closed && epoch == _epoch) setState(() => _work = null);
    }
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    ++_epoch;
    // These calls fence capture startup and in-flight synthesis at the studio.
    if (_work != _EditorWork.stop) {
      final capture =
          _recording ||
          _work == _EditorWork.record ||
          _work == _EditorWork.finish;
      unawaited(_cleanup(recording: capture).catchError((Object _) {}));
    }
    _comparison = null;
    _reference = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_closed) return;
    if (state == AppLifecycleState.resumed) {
      setState(() => _foreground = true);
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      if (!_foreground) return;
      setState(() => _foreground = false);
      // The system document chooser can hide this app before returning bytes.
      // Do not share the chooser's lifetime with microphone or audio work.
      if (_media) unawaited(_interrupt(invalidate: true));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _close();
    _name.dispose();
    _transcript.dispose();
    _audition.dispose();
    super.dispose();
  }

  void _invalidate() {
    setState(() {
      _comparison = null;
      _notice = null;
      _error = null;
    });
    if (_playRequested) unawaited(_interrupt(invalidate: true));
  }

  void _adjust(VoiceProfileTuning tuning) {
    if (!_idle || tuning == _tuning) return;
    _tuning = tuning;
    _invalidate();
  }

  Future<void> _compare(Strings s) {
    final reference = _reference;
    final text = _audition.text.trim();
    if (!_idle ||
        !_current ||
        !widget.model ||
        reference == null ||
        text.isEmpty) {
      return Future.value();
    }
    FocusScope.of(context).unfocus();
    setState(() => _comparison = null);
    return _run(
      _EditorWork.compare,
      () => _studio.compare(
        reference: reference,
        referenceTranscript: _transcript.text.trim(),
        text: text,
        tuning: _tuning,
      ),
      (result) => _comparison = result,
      s.localVoiceProfilesCompareError,
    );
  }

  Future<void> _play(VoiceProfilePreview preview, Strings s) async {
    final result = _comparison;
    if (!_idle ||
        result == null ||
        ![result.original, result.clone, result.tuned].contains(preview)) {
      return;
    }
    await _run(
      _EditorWork.play,
      () {
        _playRequested = true;
        final target = _comparisonLevel(result);
        final attenuation = !_matchPreviewLevels || target == null
            ? 0.0
            : (target - preview.metrics.levelDbfs)
                  .clamp(VoiceProfileTuning.minOutputDb, 0)
                  .toDouble();
        return _studio.play(preview.wav, attenuationDb: attenuation);
      },
      (_) {},
      s.localClonePreviewError,
    );
  }

  double? _comparisonLevel(VoiceProfileComparison result) {
    final levels = [
      result.original.metrics.levelDbfs,
      result.clone.metrics.levelDbfs,
      result.tuned.metrics.levelDbfs,
    ]..sort();
    // Do not match against silence or amplify a quiet clip into clipping.
    if (levels.any((level) => !level.isFinite || level < -80)) return null;
    return levels.first;
  }

  bool get _named => _name.text.trim().isNotEmpty;
  bool get _canSave =>
      _idle &&
      _named &&
      (_tuningChanged ? !_active && _hasComparison : _metadataChanged);
  bool get _canApply =>
      _idle && _named && _active && _tuningChanged && _hasComparison;
  bool get _canUse =>
      _idle &&
      _saved != null &&
      !_active &&
      !_metadataChanged &&
      !_tuningChanged &&
      _hasComparison &&
      widget.model;

  Future<void> _save(Strings s, {bool apply = false}) async {
    if (!(apply ? _canApply : _canSave)) return;
    FocusScope.of(context).unfocus();
    await _run(
      _EditorWork.write,
      () async {
        final saved = _saved;
        final name = _name.text.trim();
        final transcript = _transcript.text.trim();
        if (saved == null) {
          return _studio.createProfile(
            name: name,
            transcript: transcript,
            reference: _reference!,
            tuning: _tuning,
          );
        }
        final profile = LocalVoiceProfile(
          id: saved.id,
          name: name,
          transcript: transcript,
          tuning: _tuning,
        );
        await _studio.updateProfile(profile, applyToActive: apply);
        return profile;
      },
      (profile) {
        _saved = profile;
        _notice = apply
            ? s.localVoiceProfilesActive
            : s.localVoiceProfilesSaved;
      },
      s.localVoiceProfilesActionError,
    );
  }

  Future<void> _use(Strings s) async {
    if (!_canUse) return;
    final id = _saved!.id;
    FocusScope.of(context).unfocus();
    await _run(
      _EditorWork.write,
      () => _studio.useProfile(id),
      (_) => _notice = s.localVoiceProfilesActive,
      s.localVoiceProfilesActionError,
    );
  }

  Widget _field(
    String id,
    TextEditingController controller,
    String label, {
    bool multiline = false,
    bool changesAudio = true,
  }) => TextField(
    key: ValueKey('voice-profile-$id'),
    controller: controller,
    readOnly: !_idle,
    maxLines: multiline ? 4 : 1,
    minLines: multiline ? 2 : 1,
    keyboardType: multiline ? TextInputType.multiline : TextInputType.text,
    decoration: InputDecoration(
      labelText: label,
      alignLabelWithHint: multiline,
    ),
    onChanged: (_) {
      if (changesAudio) {
        _invalidate();
      } else {
        setState(() => _notice = null);
      }
    },
  );

  List<Widget> _referenceControls(Strings s) => [
    HermesSectionHeader(s.localVoiceProfilesReference),
    if (_saved != null) ...[
      _support(context, s.localVoiceProfilesSavedReference),
      if (_reference == null && _work != _EditorWork.load)
        HermesSecondaryButton(
          label: s.commonRetry,
          onTap: _idle ? _load : null,
        ),
    ] else ...[
      _support(context, s.localVoiceProfilesGuide),
      Text(s.localClonePreviewSample, style: HermesType.title),
      if (_recording ||
          _work == _EditorWork.record ||
          _work == _EditorWork.finish) ...[
        _status(switch (_work) {
          _EditorWork.record => s.localCloneStarting,
          _EditorWork.finish => s.localCloneFinishing,
          _ => s.localCloneRecording,
        }),
        if (_recording)
          HermesSecondaryButton(
            label: s.localCloneStopRecording,
            icon: Icons.stop_rounded,
            onTap: _work == null ? () => _finish(s) : null,
          ),
        HermesSecondaryButton(label: s.commonCancel, onTap: _interrupt),
      ] else ...[
        HermesSecondaryButton(
          label: s.localCloneRecord,
          icon: Icons.mic_none_rounded,
          onTap: _idle ? () => _start(s) : null,
        ),
        HermesSecondaryButton(
          label: s.localCloneImport,
          icon: Icons.upload_file_outlined,
          onTap: _idle ? () => _pick(s) : null,
        ),
        if (widget.canImportLegacy) ...[
          HermesSecondaryButton(
            label: s.myVoicesImportLegacy,
            icon: Icons.copy_outlined,
            onTap: _idle ? () => _copy(s) : null,
          ),
          _support(context, s.myVoicesImportLegacyHelp),
        ],
      ],
    ],
    if (_reference != null)
      _status(s.localVoiceProfilesReferenceReady, tone: HermesStatusTone.ok),
    if (_error case final error? when _referenceFeedback)
      _status(error, tone: HermesStatusTone.warn),
    if (_notice case final notice? when _referenceFeedback) _status(notice),
    _field(
      'transcript',
      _transcript,
      s.localVoiceProfilesTranscript,
      multiline: true,
    ),
    _support(context, s.localVoiceProfilesTranscriptHelp),
    if (_saved == null && _recordedReference && _transcript.text.isEmpty)
      HermesSecondaryButton(
        label: s.localVoiceProfilesUseGuide,
        onTap: _idle
            ? () {
                _transcript.text = s.localClonePreviewSample;
                _invalidate();
              }
            : null,
      ),
  ];

  bool get _referenceFeedback => switch (_lastWork) {
    _EditorWork.load ||
    _EditorWork.pick ||
    _EditorWork.copy ||
    _EditorWork.record ||
    _EditorWork.finish => true,
    _ => false,
  };

  Widget _slider(
    String id,
    String label,
    double value,
    double min,
    double max,
    int divisions,
    VoiceProfileTuning Function(double) change,
  ) {
    final number = _number(value, 2);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label),
        ExcludeSemantics(child: Text(number)),
        Semantics(
          label: label,
          child: Slider(
            key: ValueKey('voice-profile-$id'),
            min: min,
            max: max,
            divisions: divisions,
            value: value,
            label: number,
            semanticFormatterCallback: (value) => _number(value, 2),
            onChanged: _idle ? (value) => _adjust(change(value)) : null,
          ),
        ),
      ],
    );
  }

  String _number(double value, int decimals) =>
      NumberFormat.decimalPatternDigits(
        locale: Localizations.localeOf(context).toLanguageTag(),
        decimalDigits: decimals,
      ).format(value);

  List<Widget> _sliders(Strings s) {
    final t = _tuning;
    return [
      _slider(
        'pace',
        s.localVoiceProfilesPace,
        t.pace,
        VoiceProfileTuning.minPace,
        VoiceProfileTuning.maxPace,
        35,
        (v) => VoiceProfileTuning(
          pace: v,
          pitchSemitones: t.pitchSemitones,
          pauseScale: t.pauseScale,
          outputDb: t.outputDb,
        ),
      ),
      _slider(
        'pitch',
        s.localVoiceProfilesPitch,
        t.pitchSemitones,
        VoiceProfileTuning.minPitch,
        VoiceProfileTuning.maxPitch,
        16,
        (v) => VoiceProfileTuning(
          pace: t.pace,
          pitchSemitones: v,
          pauseScale: t.pauseScale,
          outputDb: t.outputDb,
        ),
      ),
      _slider(
        'pause',
        s.localVoiceProfilesPause,
        t.pauseScale,
        VoiceProfileTuning.minPause,
        VoiceProfileTuning.maxPause,
        25,
        (v) => VoiceProfileTuning(
          pace: t.pace,
          pitchSemitones: t.pitchSemitones,
          pauseScale: v,
          outputDb: t.outputDb,
        ),
      ),
      _slider(
        'output',
        s.localVoiceProfilesOutput,
        t.outputDb,
        VoiceProfileTuning.minOutputDb,
        VoiceProfileTuning.maxOutputDb,
        30,
        (v) => VoiceProfileTuning(
          pace: t.pace,
          pitchSemitones: t.pitchSemitones,
          pauseScale: t.pauseScale,
          outputDb: v,
        ),
      ),
      HermesSecondaryButton(
        label: s.localVoiceProfilesReset,
        icon: Icons.restart_alt_rounded,
        onTap: !_idle || t.isNeutral
            ? null
            : () => _adjust(const VoiceProfileTuning()),
      ),
    ];
  }

  List<Widget> _results(VoiceProfileComparison result, Strings s) {
    final clips = [
      (s.localVoiceProfilesOriginal, result.original),
      (s.localVoiceProfilesClone, result.clone),
      (s.localVoiceProfilesTuned, result.tuned),
    ];
    final originalPause = result.original.metrics.pauseSeconds;
    final tunedPause = result.tuned.metrics.pauseSeconds;
    final canLengthenPauses =
        result.sameWords &&
        tunedPause > 0 &&
        originalPause - tunedPause >= 0.15 &&
        _tuning.pauseScale < VoiceProfileTuning.maxPause;
    Widget metric(
      String label,
      double? Function(VoiceProfileMetrics) read,
      int precision,
    ) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _support(context, label),
        Row(
          children: [
            for (final (name, clip) in clips)
              Expanded(
                child: Builder(
                  builder: (context) {
                    final value = read(clip.metrics);
                    final text = value == null || !value.isFinite
                        ? '—'
                        : _number(value, precision);
                    return Semantics(
                      label: '$name: $label',
                      child: Text(text, textAlign: TextAlign.center),
                    );
                  },
                ),
              ),
          ],
        ),
      ],
    );
    return [
      _support(context, s.localVoiceProfilesComparisonHelp),
      if (!result.sameWords)
        _status(
          _transcript.text.trim().isEmpty
              ? s.localVoiceProfilesUnknownWords
              : s.localVoiceProfilesDifferentWords,
        ),
      Row(
        spacing: 4,
        children: [
          for (final (label, clip) in clips)
            Expanded(
              child: HermesSecondaryButton(
                label: label,
                icon: Icons.play_arrow_rounded,
                onTap: _idle ? () => _play(clip, s) : null,
              ),
            ),
        ],
      ),
      HermesSwitchTile(
        title: s.localVoiceProfilesMatchLevels,
        subtitle: s.localVoiceProfilesMatchLevelsHelp,
        contentPadding: EdgeInsets.zero,
        value: _comparisonLevel(result) != null && _matchPreviewLevels,
        onChanged: _idle && _comparisonLevel(result) != null
            ? (value) => setState(() => _matchPreviewLevels = value)
            : null,
      ),
      if (canLengthenPauses) ...[
        _support(context, s.localVoiceProfilesShorterPauses),
        HermesSecondaryButton(
          label: s.localVoiceProfilesTryLongerPauses,
          onTap: _idle
              ? () {
                  final scale =
                      (_tuning.pauseScale * originalPause / tunedPause)
                          .clamp(
                            VoiceProfileTuning.minPause,
                            VoiceProfileTuning.maxPause,
                          )
                          .toDouble();
                  _adjust(
                    VoiceProfileTuning(
                      pace: _tuning.pace,
                      pitchSemitones: _tuning.pitchSemitones,
                      pauseScale: scale,
                      outputDb: _tuning.outputDb,
                    ),
                  );
                }
              : null,
        ),
      ],
      metric(s.localVoiceProfilesDuration, (m) => m.durationSeconds, 2),
      metric(s.localVoiceProfilesPauseTime, (m) => m.pauseSeconds, 2),
      metric(s.localVoiceProfilesLevel, (m) => m.levelDbfs, 1),
      metric(s.localVoiceProfilesMedianPitch, (m) => m.medianPitchHz, 0),
      metric(s.localVoiceProfilesLowPitch, (m) => m.lowPitchHz, 0),
      metric(s.localVoiceProfilesHighPitch, (m) => m.highPitchHz, 0),
      if (result.sameWords && _transcript.text.trim().isNotEmpty)
        metric(s.localVoiceProfilesWpm, (m) => m.scriptWordsPerMinute, 0),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final s = Strings.of(context);
    final comparing = _work == _EditorWork.compare;
    return PopScope<void>(
      canPop: _work != _EditorWork.write,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _close();
      },
      child: HermesPage(
        title: _saved == null
            ? s.localVoiceProfilesNew
            : s.localVoiceProfilesEditTitle,
        listKey: const ValueKey('voice-profiles-editor'),
        children: [
          if (_work != null) _inset(const LinearProgressIndicator()),
          if (!widget.model)
            _inset(_support(context, s.myVoicesModelNeededToPreview)),
          _inset(
            _field(
              'name',
              _name,
              s.localVoiceProfilesName,
              changesAudio: false,
            ),
          ),
          for (final child in _referenceControls(s)) _inset(child),
          _inset(HermesSectionHeader(s.localVoiceProfilesTuning)),
          for (final child in _sliders(s)) _inset(child),
          _inset(
            _field(
              'audition',
              _audition,
              s.localVoiceProfilesAudition,
              multiline: true,
            ),
          ),
          _inset(_support(context, s.localVoiceProfilesAuditionHelp)),
          if (_transcript.text.trim().isNotEmpty &&
              _transcript.text.trim() != _audition.text.trim())
            _inset(
              HermesSecondaryButton(
                label: s.localVoiceProfilesUseReferenceWords,
                onTap: _idle
                    ? () {
                        _audition.text = _transcript.text.trim();
                        _invalidate();
                      }
                    : null,
              ),
            ),
          if (comparing) _inset(_status(s.localVoiceProfilesComparing)),
          _inset(
            HermesSecondaryButton(
              label: s.localVoiceProfilesCompare,
              icon: Icons.graphic_eq_rounded,
              onTap:
                  _idle &&
                      widget.model &&
                      _reference != null &&
                      _audition.text.trim().isNotEmpty
                  ? () => _compare(s)
                  : null,
            ),
          ),
          if (comparing ||
              _playRequested ||
              _work == _EditorWork.play ||
              _work == _EditorWork.stop)
            _inset(
              HermesSecondaryButton(
                label: s.localCloneStopPreview,
                icon: Icons.stop_rounded,
                onTap: _work == _EditorWork.stop ? null : _interrupt,
              ),
            ),
          if (_comparison case final result?)
            for (final child in _results(result, s)) _inset(child),
          if (!_hasComparison && widget.model)
            _inset(_support(context, s.localVoiceProfilesCompareFirst)),
          if (_error case final error? when !_referenceFeedback)
            _inset(_status(error, tone: HermesStatusTone.warn)),
          if (_notice case final notice? when !_referenceFeedback)
            _inset(_status(notice)),
          if (_active && _tuningChanged) ...[
            _inset(_support(context, s.localVoiceProfilesApplyHelp)),
            _inset(
              HermesPrimaryButton(
                label: s.localVoiceProfilesApply,
                onTap: _canApply ? () => _save(s, apply: true) : null,
              ),
            ),
          ] else ...[
            _inset(
              HermesPrimaryButton(
                label: s.localVoiceProfilesSave,
                onTap: _canSave ? () => _save(s) : null,
              ),
            ),
            if (!_active)
              _inset(
                HermesSecondaryButton(
                  label: s.localCloneUse,
                  icon: Icons.check_rounded,
                  onTap: _canUse ? () => _use(s) : null,
                ),
              ),
          ],
        ],
      ),
    );
  }
}
