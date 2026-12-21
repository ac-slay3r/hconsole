import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../l10n/app_localizations.dart';
import '../design/hermes_design.dart';
import '../services/voice/guided_recording_quality.dart';
import '../services/voice/local_voice_clone_controller.dart';
import '../services/voice/local_voice_clone_model.dart';
import '../services/voice/local_voice_clone_picker.dart';
import '../services/voice/local_voice_clone_sample.dart';
import '../services/voice/local_voice_fidelity_coach.dart';
import '../services/voice/local_voice_profile.dart';
import '../services/voice/local_voice_starter.dart';

import '../services/voice/voice_service.dart';
import '../theme/app_theme.dart';
import '../widgets/hermes_ui.dart'
    show
        HermesCard,
        HermesPrimaryButton,
        HermesSecondaryButton,
        HermesSwitchTile;
import '../widgets/voice_profile_history_panel.dart';
import 'local_voice_starter_picker.dart';
import 'voice_pronunciation_editor.dart';
import 'voice_reference_editor.dart';
import 'voice_studio_audition_screen.dart';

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
  bool _modeChoiceOpen = false;
  _ModelWork? _modelWork;
  _ModelWork? _failedModelWork;
  String? _error;
  List<LocalVoiceProfile> _profiles = const [];

  bool get _model => _clone == null
      ? _fallbackModelReady
      : _modelChecked && _failedModelWork == null && _clone!.modelReady;
  bool get _actionsBusy =>
      _busy ||
      _modeChoiceOpen ||
      _replyPreferenceBusy ||
      _modelWork != null ||
      (_clone?.isBusy ?? false);
  bool get _current => mounted && ModalRoute.isCurrentOf(context) == true;
  // Restoring an inherited/previous voice needs neither the local model nor
  // reference data, even while a shared install or readiness check is running.
  bool get _restoreBusy => _busy || _modeChoiceOpen || _replyPreferenceBusy;
  bool get _sharedChoiceUncertain =>
      widget.replyVoice?.sharedPlaybackChoiceUncertain ?? false;
  VoiceProfileHistory? get _history =>
      _studio is VoiceProfileHistory ? _studio as VoiceProfileHistory : null;

  List<LocalVoiceProfile> _versions(String id) => [
    for (final entry in _profiles)
      if (entry.version?.parentId == id) entry,
  ];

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
    if (_restoreBusy ||
        !_current ||
        (_manualProfileId(widget.replyVoice, _studio) == null &&
            !_sharedChoiceUncertain)) {
      return;
    }
    // Restoring the previous route does not require an installed model.
    await _run(
      () => _setManualVoice(widget.replyVoice, _studio, null, () => _current),
      Strings.of(context).localVoiceProfilesActionError,
    );
    if (mounted && _error == null) await _refresh();
  }

  Future<void> _retrySharedVoice(String id) => _change(() async {
    if (!_sharedChoiceUncertain ||
        _studio.activeProfileId != id ||
        widget.replyVoice?.defaultPlaybackProfileId(
              PlaybackProfileRoute.manualReadAloud,
            ) !=
            null) {
      return;
    }
    // A history entry can also be the shared voice. Retrying it must not
    // write a separate Manual override or leave the shared key uncertain.
    await _studio.useProfile(id);
  });

  Future<void> _edit([LocalVoiceProfile? profile]) =>
      _openEditor(profile: profile);

  Future<void> _startWithStarter() async {
    if (_actionsBusy || !_current || !_model) return;
    final starter = await showLocalVoiceStarterPicker(context);
    if (starter != null &&
        _current &&
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      await _openEditor(starter: starter);
    }
  }

  Future<void> _openEditor({
    LocalVoiceProfile? profile,
    VoiceStarterSelection? starter,
    bool createVersion = false,
  }) async {
    if (_actionsBusy || !_current || (profile == null && !_model)) return;
    final history = createVersion ? _history : null;
    if (createVersion && (history == null || profile == null || !_model)) {
      return;
    }
    final active = _manualProfileId(widget.replyVoice, _studio);
    final comparison = profile == null
        ? null
        : _versions(
                profile.id,
              ).where((entry) => entry.id == active).firstOrNull ??
              profile;
    await Navigator.of(context).push<void>(
      _ProfileEditorRoute(
        builder: (_) => _ProfileEditor(
          studio: _studio,
          replyVoice: widget.replyVoice,
          profile: profile,
          starter: starter,
          history: history,
          comparisonProfile: comparison,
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

  Future<void> _useHistory(LocalVoiceProfile parent, String id) =>
      _change(() async {
        final voice = widget.replyVoice;
        if (voice == null) {
          await _studio.useProfile(id);
        } else if (!await voice.useVoiceProfileHistoryEntry(
          parent.id,
          id,
          isCurrent: () => _current,
        )) {
          throw StateError('The voice selection could not be saved.');
        }
      });

  Future<void> _openGuidedRecording() async {
    if (_actionsBusy || !_current || !_model) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => _GuidedRecording(studio: _studio),
      ),
    );
    if (mounted) await _refresh();
  }

  Future<void> _openPronunciation([LocalVoiceProfile? profile]) async {
    final voice = widget.replyVoice;
    if (voice == null || !_current || _actionsBusy) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => VoicePronunciationEditor(
          store: voice.voicePronunciationStore,
          profileId: profile?.id,
          profileName: profile?.name,
          playPreview: _model && (profile != null || _profiles.isNotEmpty)
              ? voice.previewVoicePronunciation
              : null,
        ),
      ),
    );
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
    if (_actionsBusy || !_current || _profileInUse(profile.id)) {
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
    if (!mounted || confirmed != true || _profileInUse(profile.id)) {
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

  bool _hasPlaybackProfile(VoiceService voice, PlaybackProfileRoute route) {
    final id = voice.defaultPlaybackProfileId(route);
    return id == null
        ? _studio.activeProfileId != null
        : _profiles.any((profile) => profile.id == id);
  }

  bool _profileInUse(String id) {
    if (_studio.activeProfileId == id) return true;
    final voice = widget.replyVoice;
    return voice != null &&
        (voice.sharedPlaybackChoiceReferences(id) ||
            PlaybackProfileRoute.values.any(
              (route) => voice.defaultPlaybackProfileId(route) == id,
            ));
  }

  String _modeLabel(Strings s, PlaybackProfileRoute route) => switch (route) {
    PlaybackProfileRoute.manualReadAloud => s.myVoicesManualDefault,
    PlaybackProfileRoute.autoRead => s.myVoicesAutoDefault,
    PlaybackProfileRoute.liveVoice => s.myVoicesLiveDefault,
  };

  String _modeChoiceLabel(Strings s, String? id) {
    if (id == null) return s.myVoicesInherit;
    for (final profile in _profiles) {
      if (profile.id == id) return profile.name;
    }
    return s.myVoicesMissingModeVoice;
  }

  Future<void> _pickModeVoice(
    Strings s,
    VoiceService voice,
    PlaybackProfileRoute route,
  ) async {
    if (!_current || _actionsBusy) return;
    final selected = voice.defaultPlaybackProfileId(route);
    var covered = false;
    setState(() {
      _modeChoiceOpen = true;
      _replyPreferenceFailed = false;
    });
    try {
      final picked = await showHermesOptions<({String? id})>(
        context: context,
        title: _modeLabel(s, route),
        subtitle: s.myVoicesModeDefaultsHelp,
        surfaceKey: const ValueKey('voice-mode-options'),
        selected: (id: selected),
        onCoveringPageChanged: (value) => covered = value,
        options: [
          HermesOption(value: (id: null), label: s.myVoicesInherit),
          for (final profile in _profiles)
            HermesOption(
              value: (id: profile.id),
              label: profile.name,
              enabled: _model,
            ),
        ],
      );

      if (!_current ||
          covered ||
          picked == null ||
          picked.id == selected ||
          voice.defaultPlaybackProfileId(route) != selected) {
        return;
      }
      final acknowledged = await voice.setDefaultPlaybackProfile(
        route,
        picked.id,
        isCurrent: () =>
            _current && !covered && identical(widget.replyVoice, voice),
      );

      if (_current && !acknowledged) _replyPreferenceFailed = true;
    } catch (_) {
      if (_current) _replyPreferenceFailed = true;
    } finally {
      if (mounted) setState(() => _modeChoiceOpen = false);
    }
  }

  Future<void> _setReplyPreference({
    required bool live,
    required bool enabled,
  }) async {
    final voice = widget.replyVoice;
    if (voice == null || !_current || _replyPreferenceBusy || _modeChoiceOpen) {
      return;
    }
    if (enabled &&
        (!_hasPlaybackProfile(
              voice,
              live
                  ? PlaybackProfileRoute.liveVoice
                  : PlaybackProfileRoute.autoRead,
            ) ||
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

  Widget _replyPlaybackCard(Strings s, VoiceService voice) {
    final auto = voice.useLocalProfileForAutoRead;
    final live = voice.useLocalProfileForLiveVoice;
    final supported = voice.localProfileLiveVoiceSupported;
    return HermesCard(
      child: Material(
        type: MaterialType.transparency,
        child: _group([
          Text(s.myVoicesPlaybackTitle, style: HermesType.title),
          for (final route in PlaybackProfileRoute.values)
            HermesSelectRow(
              title: _modeLabel(s, route),
              value: _modeChoiceLabel(s, voice.defaultPlaybackProfileId(route)),
              onTap: !_ready || _actionsBusy
                  ? null
                  : () => _pickModeVoice(s, voice, route),
            ),
          if (!_hasPlaybackProfile(voice, PlaybackProfileRoute.autoRead) &&
              !_hasPlaybackProfile(voice, PlaybackProfileRoute.liveVoice))
            _support(context, s.myVoicesPlaybackSelectFirst),
          HermesSwitchTile(
            controlKey: const ValueKey('my-voices-auto-read'),
            title: s.myVoicesAutoReadTitle,
            subtitle: s.myVoicesAutoReadHelp,
            value: auto,
            onChanged:
                !_actionsBusy &&
                    (_hasPlaybackProfile(
                          voice,
                          PlaybackProfileRoute.autoRead,
                        ) ||
                        auto)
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
                !_actionsBusy &&
                    ((_hasPlaybackProfile(
                              voice,
                              PlaybackProfileRoute.liveVoice,
                            ) &&
                            supported) ||
                        live)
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
    final active = _manualProfileId(widget.replyVoice, _studio);
    final hasManualOverride =
        widget.replyVoice?.defaultPlaybackProfileId(
          PlaybackProfileRoute.manualReadAloud,
        ) !=
        null;
    final retryShared = !hasManualOverride && _sharedChoiceUncertain;
    final retryManual = hasManualOverride
        ? widget.replyVoice!.manualPlaybackChoiceUncertain
        : retryShared;
    return HermesPage(
      title: s.localCloneMyVoices,
      listKey: const ValueKey('voice-profiles-library'),
      children: [
        _inset(_support(context, s.myVoicesPrivacy)),
        if (_clone case final clone?) _inset(_modelCard(s, clone)),
        if (widget.replyVoice case final voice?)
          _inset(
            ListenableBuilder(
              listenable: voice.playbackProfileChoices,
              builder: (_, _) => _replyPlaybackCard(s, voice),
            ),
          ),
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
          _inset(
            HermesSecondaryButton(
              label: 'Create without recording',
              icon: Icons.auto_awesome_outlined,
              onTap: _actionsBusy || !_model ? null : _startWithStarter,
            ),
          ),
          _inset(
            HermesSecondaryButton(
              label: s.guidedVoiceTitle,
              icon: Icons.mic_none_rounded,
              onTap: _actionsBusy || !_model ? null : _openGuidedRecording,
            ),
          ),
          if (widget.replyVoice != null)
            _inset(
              HermesSecondaryButton(
                label: s.voicePronunciationTitle,
                icon: Icons.record_voice_over_outlined,
                onTap: _actionsBusy ? null : _openPronunciation,
              ),
            ),
          if (_profiles.isEmpty)
            _inset(_support(context, s.localVoiceProfilesEmpty)),
        ],
        if (active != null || retryShared)
          _inset(
            HermesSecondaryButton(
              label: hasManualOverride
                  ? s.myVoicesRestoreSharedManual
                  : s.localVoiceProfilesPrevious,
              icon: Icons.undo_rounded,
              onTap: _restoreBusy ? null : _restorePreviousVoice,
            ),
          ),
        if (_clone case final clone?
            when clone.hasSavedVoice || clone.isRemovalPending)
          _inset(_legacyCard(s, clone)),
        if (_ready)
          for (final profile in _profiles.where((p) => p.version == null))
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
                  if (_history != null) ...[
                    HermesSecondaryButton(
                      label: 'Create a version or style',
                      icon: Icons.tune_rounded,
                      onTap: _actionsBusy || !_model
                          ? null
                          : () => _openEditor(
                              profile: profile,
                              createVersion: true,
                            ),
                    ),
                    if (_versions(profile.id).isNotEmpty)
                      VoiceProfileHistoryPanel(
                        original: profile,
                        versions: _versions(profile.id),
                        manualProfileId: active,
                        retrySelected: retryManual,
                        onUse: _actionsBusy || !_model
                            ? null
                            : (id) => retryShared && id == active
                                  ? _retrySharedVoice(id)
                                  : _useHistory(profile, id),
                        protectedIds: {
                          for (final entry in _profiles)
                            if (_profileInUse(entry.id)) entry.id,
                        },
                        onRequestDelete: _actionsBusy
                            ? null
                            : (id) {
                                final entry = _versions(
                                  profile.id,
                                ).where((e) => e.id == id).firstOrNull;
                                if (entry != null) unawaited(_delete(entry, s));
                              },
                      ),
                  ],
                  if (widget.replyVoice != null)
                    HermesSecondaryButton(
                      label: s.voicePronunciationProfileAction,
                      icon: Icons.record_voice_over_outlined,
                      onTap: _actionsBusy
                          ? null
                          : () => _openPronunciation(profile),
                    ),
                  if (active != profile.id ||
                      (retryManual && _versions(profile.id).isEmpty))
                    HermesSecondaryButton(
                      label: active == profile.id
                          ? 'Retry voice selection'
                          : s.localCloneUse,
                      icon: Icons.check_rounded,
                      onTap: _actionsBusy || !_model
                          ? null
                          : retryShared && active == profile.id
                          ? () => _retrySharedVoice(profile.id)
                          : () => _change(
                              () => _setManualVoice(
                                widget.replyVoice,
                                _studio,
                                profile.id,
                                () => _current,
                              ),
                            ),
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
                    onTap:
                        _actionsBusy ||
                            _profileInUse(profile.id) ||
                            _versions(profile.id).isNotEmpty
                        ? null
                        : () => _delete(profile, s),
                  ),
                  if (_versions(profile.id).isNotEmpty)
                    _support(
                      context,
                      'Remove saved versions and styles before removing the original.',
                    ),
                  if (_profileInUse(profile.id))
                    _support(
                      context,
                      active == profile.id
                          ? s.localVoiceProfilesActiveDeleteHelp
                          : s.myVoicesAssignedDeleteHelp,
                    ),
                ]),
              ),
            ),
      ],
    );
  }
}

String? _manualProfileId(VoiceService? voice, VoiceProfileStudio studio) =>
    voice?.defaultPlaybackProfileId(PlaybackProfileRoute.manualReadAloud) ??
    studio.activeProfileId;

Future<void> _setManualVoice(
  VoiceService? voice,
  VoiceProfileStudio studio,
  String? id,
  bool Function() isCurrent,
) async {
  if (!isCurrent()) return;
  if (voice != null &&
      voice.defaultPlaybackProfileId(PlaybackProfileRoute.manualReadAloud) !=
          null) {
    if (!await voice.setDefaultPlaybackProfile(
      PlaybackProfileRoute.manualReadAloud,
      id,
      isCurrent: isCurrent,
    )) {
      throw StateError('The local Read Aloud choice was not saved.');
    }
  } else if (id == null) {
    await studio.usePreviousVoice();
  } else {
    await studio.useProfile(id);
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

enum _TakeSlot { a, b }

extension on _TakeSlot {
  String get label => this == _TakeSlot.a ? 'A' : 'B';
}

enum _GuidedWork { start, finish, compare, play, write, stop }

typedef _GuidedTake = ({Uint8List wav, GuidedRecordingQuality quality});

/// Two memory-only reference slots. This route never selects a playback voice.
class _GuidedRecording extends StatefulWidget {
  const _GuidedRecording({required this.studio});

  final VoiceProfileStudio studio;

  @override
  State<_GuidedRecording> createState() => _GuidedRecordingState();
}

class _GuidedRecordingState extends State<_GuidedRecording>
    with WidgetsBindingObserver {
  VoiceProfileStudio get _studio => widget.studio;
  final _takes = <_TakeSlot, _GuidedTake>{};
  final _name = TextEditingController();
  final _heard = <_TakeSlot>{};
  Map<_TakeSlot, VoiceProfilePreview> _previews = const {};
  _TakeSlot? _generatingSlot;
  _TakeSlot? _chosen;
  _TakeSlot? _captureSlot;
  _GuidedWork? _work;
  String? _error;
  int _epoch = 0;
  bool _scriptConfirmed = false;
  bool _foreground = true;
  bool _closed = false;

  bool get _current =>
      mounted &&
      !_closed &&
      _foreground &&
      ModalRoute.isCurrentOf(context) == true;
  bool get _idle => _foreground && _work == null && _captureSlot == null;
  bool get _capturing =>
      _captureSlot != null ||
      _work == _GuidedWork.start ||
      _work == _GuidedWork.finish;
  bool get _auditioning =>
      _work == _GuidedWork.compare || _work == _GuidedWork.play;
  bool get _hasBothTakes => _takes.length == _TakeSlot.values.length;
  bool get _heardBoth => _heard.length == _TakeSlot.values.length;
  bool get _canSave =>
      _idle && _heardBoth && _chosen != null && _name.text.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  bool _owns(int epoch) => _current && epoch == _epoch;

  Future<void> _perform<T>(
    _GuidedWork work,
    Future<T> Function(int) run,
    void Function(T) commit,
    String failure, {
    VoidCallback? begin,
  }) async {
    if (!_current || _work != null) return;
    final epoch = ++_epoch;
    setState(() {
      _work = work;
      _error = null;
      begin?.call();
    });
    try {
      final value = await run(epoch);
      if (_owns(epoch)) setState(() => commit(value));
    } catch (_) {
      if (_owns(epoch)) {
        setState(() {
          if (work == _GuidedWork.start) _captureSlot = null;
          _error = failure;
        });
      }
    } finally {
      if (mounted && !_closed && epoch == _epoch) {
        final owns = _owns(epoch);
        setState(() {
          if (work == _GuidedWork.finish ||
              (work == _GuidedWork.start && !owns)) {
            _captureSlot = null;
          }
          _work = null;
        });
      }
    }
  }

  Future<void> _record(_TakeSlot slot, Strings s) async {
    if (!_idle || _takes.containsKey(slot)) return;
    await _perform(
      _GuidedWork.start,
      (_) => _studio.startRecording(),
      (_) {},
      s.localCloneRecordError,
      begin: () => _captureSlot = slot,
    );
  }

  Future<void> _finish(Strings s) async {
    final slot = _captureSlot;
    if (slot == null) return;
    await _perform<_GuidedTake?>(
      _GuidedWork.finish,
      (epoch) async {
        final wav = await _studio.stopRecording();
        if (!_owns(epoch)) return null;
        if (wav == null) throw StateError('No recording was captured.');
        final quality = await GuidedRecordingQuality.inspect(wav);
        if (!_owns(epoch)) return null;
        return (
          wav: Uint8List.fromList(wav).asUnmodifiableView(),
          quality: quality,
        );
      },
      (take) {
        if (take != null) _takes[slot] = take;
      },
      s.localCloneRecordError,
    );
  }

  void _resetAudition() {
    _previews = const {};
    _heard.clear();
    _chosen = null;
  }

  void _dropTakes() {
    _takes.clear();
    _scriptConfirmed = false;
    _resetAudition();
  }

  Future<void> _compare(Strings s) async {
    if (!_idle || !_hasBothTakes || !_scriptConfirmed) return;
    await _perform<Map<_TakeSlot, VoiceProfilePreview>>(
      _GuidedWork.compare,
      (epoch) async {
        final previews = <_TakeSlot, VoiceProfilePreview>{};
        for (final slot in _TakeSlot.values) {
          if (!_owns(epoch)) return const {};
          setState(() => _generatingSlot = slot);
          final result = await _studio.compare(
            reference: _takes[slot]!.wav,
            referenceTranscript: s.guidedVoiceCaptureScript,
            text: s.guidedVoiceAuditionScript,
            tuning: const VoiceProfileTuning(),
          );
          previews[slot] = result.clone;
        }
        return previews;
      },
      (previews) => _previews = previews,
      s.localVoiceProfilesCompareError,
      begin: _resetAudition,
    );
  }

  double? get _targetLevel {
    final a = _previews[_TakeSlot.a]?.metrics.levelDbfs;
    final b = _previews[_TakeSlot.b]?.metrics.levelDbfs;
    if (a == null ||
        b == null ||
        !a.isFinite ||
        !b.isFinite ||
        a < -80 ||
        b < -80) {
      return null;
    }
    return a < b ? a : b;
  }

  Future<void> _play(_TakeSlot slot, Strings s) async {
    final preview = _previews[slot];
    if (!_idle || preview == null) return;
    final level = _targetLevel;
    final attenuation = level == null
        ? 0.0
        : (level - preview.metrics.levelDbfs)
              .clamp(VoiceProfileTuning.minOutputDb, 0.0)
              .toDouble();
    await _perform<void>(
      _GuidedWork.play,
      (_) => _studio.play(preview.wav, attenuationDb: attenuation),
      (_) => _heard.add(slot),
      s.localClonePreviewError,
    );
  }

  Future<void> _save(Strings s) async {
    if (!_canSave || !_current) return;
    final take = _takes[_chosen]!;
    final name = _name.text.trim();
    FocusScope.of(context).unfocus();
    var saved = false;
    await _perform<LocalVoiceProfile>(
      _GuidedWork.write,
      (_) => _studio.createProfile(
        name: name,
        transcript: s.guidedVoiceCaptureScript,
        reference: take.wav,
        tuning: const VoiceProfileTuning(),
      ),
      (_) => saved = true,
      s.localVoiceProfilesActionError,
    );
    if (mounted && saved && _current) Navigator.of(context).pop();
  }

  Future<void> _cleanup({required bool capture}) async {
    await Future.wait([
      if (capture) Future<void>.sync(_studio.cancelRecording),
      Future<void>.sync(_studio.stop),
    ]);
  }

  Future<void> _interrupt({bool dropTakes = false}) async {
    if (_work == _GuidedWork.stop) {
      if (dropTakes) setState(_dropTakes);
      return;
    }
    final capture = _capturing;
    final failure = Strings.of(context).localVoiceProfilesStopError;
    final epoch = ++_epoch;
    setState(() {
      _work = _GuidedWork.stop;
      _captureSlot = null;
      if (dropTakes) _dropTakes();
    });
    try {
      await _cleanup(capture: capture);
    } catch (_) {
      if (_owns(epoch)) setState(() => _error = failure);
    } finally {
      if (mounted && !_closed && epoch == _epoch) setState(() => _work = null);
    }
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    ++_epoch;
    if (_capturing || _auditioning) {
      unawaited(_cleanup(capture: _capturing).catchError((Object _) {}));
    }
    _dropTakes();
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
      if (_capturing || _auditioning) {
        unawaited(_interrupt(dropTakes: true));
      } else {
        setState(_dropTakes);
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _close();
    _name.dispose();
    super.dispose();
  }

  Widget _takeCard(_TakeSlot slot, Strings s) {
    final take = _takes[slot];
    return HermesCard(
      child: _group([
        Text(s.guidedVoiceTakeTitle(slot.label), style: HermesType.title),
        if (take != null) ...[
          if (take.quality.clipping)
            _status(s.guidedVoiceQualityClipping, tone: HermesStatusTone.warn),
          if (take.quality.lowLevel)
            _status(s.guidedVoiceQualityLow, tone: HermesStatusTone.warn),
          if (take.quality.longSilence)
            _status(s.guidedVoiceQualitySilence, tone: HermesStatusTone.warn),
          if (!take.quality.clipping &&
              !take.quality.lowLevel &&
              !take.quality.longSilence)
            _status(s.guidedVoiceQualityClear),
        ] else if (_captureSlot == slot) ...[
          _status(switch (_work) {
            _GuidedWork.start => s.localCloneStarting,
            _GuidedWork.finish => s.guidedVoiceAnalyzing,
            _ => s.localCloneRecording,
          }),
          if (_work == null)
            HermesSecondaryButton(
              label: s.localCloneStopRecording,
              icon: Icons.stop_rounded,
              onTap: () => _finish(s),
            ),
          HermesSecondaryButton(label: s.commonCancel, onTap: _interrupt),
        ] else
          HermesSecondaryButton(
            label: s.guidedVoiceRecordTake(slot.label),
            icon: Icons.mic_none_rounded,
            onTap: _idle ? () => _record(slot, s) : null,
          ),
      ]),
    );
  }

  List<Widget> _auditionControls(Strings s) => [
    _inset(_support(context, s.guidedVoiceCompareHelp)),
    _inset(
      Material(
        type: MaterialType.transparency,
        child: HermesSwitchTile(
          title: s.guidedVoiceConfirmScript,
          value: _scriptConfirmed,
          onChanged: _idle
              ? (value) => setState(() {
                  _scriptConfirmed = value;
                  _resetAudition();
                })
              : null,
        ),
      ),
    ),
    if (_work == _GuidedWork.compare) ...[
      _inset(_status(s.guidedVoiceGeneratingTake(_generatingSlot!.label))),
      _inset(HermesSecondaryButton(label: s.commonCancel, onTap: _interrupt)),
    ] else if (_previews.isEmpty)
      _inset(
        HermesPrimaryButton(
          label: s.guidedVoiceGenerate,
          onTap: _idle && _scriptConfirmed ? () => _compare(s) : null,
        ),
      ),
    if (_previews.isNotEmpty) ...[
      _inset(Text(s.guidedVoiceAuditionScript, style: HermesType.title)),
      _inset(
        _support(
          context,
          _targetLevel == null
              ? s.guidedVoiceUnmatchedPlayback
              : s.guidedVoiceMatchedPlayback,
        ),
      ),
      if (_work == _GuidedWork.play)
        _inset(
          HermesSecondaryButton(
            label: s.localCloneStopPreview,
            onTap: _interrupt,
          ),
        ),
      for (final slot in _TakeSlot.values) ...[
        _inset(
          HermesSecondaryButton(
            label: s.guidedVoicePlayPreview(slot.label),
            icon: Icons.play_arrow_rounded,
            onTap: _idle ? () => _play(slot, s) : null,
          ),
        ),
        _inset(
          HermesSecondaryButton(
            label: _chosen == slot
                ? s.guidedVoiceChosenTake(slot.label)
                : s.guidedVoiceChooseTake(slot.label),
            onTap: _idle && _heardBoth && _chosen != slot
                ? () => setState(() => _chosen = slot)
                : null,
          ),
        ),
      ],
      _inset(
        TextField(
          key: const ValueKey('guided-voice-profile-name'),
          controller: _name,
          readOnly: !_idle,
          decoration: InputDecoration(labelText: s.localVoiceProfilesName),
          onChanged: (_) => setState(() {}),
        ),
      ),
      _inset(_support(context, s.guidedVoiceSaveHelp)),
      _inset(
        HermesPrimaryButton(
          label: s.guidedVoiceSave,
          onTap: _canSave ? () => _save(s) : null,
        ),
      ),
    ],
  ];

  @override
  Widget build(BuildContext context) {
    final s = Strings.of(context);
    return PopScope<void>(
      canPop: _work != _GuidedWork.write,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _close();
      },
      child: HermesPage(
        title: s.guidedVoiceTitle,
        listKey: const ValueKey('guided-voice-recording'),
        children: [
          if (_work != null) _inset(const LinearProgressIndicator()),

          _inset(_support(context, s.guidedVoiceCaptureHelp)),
          _inset(Text(s.guidedVoiceCaptureScript, style: HermesType.title)),
          if (_error case final error?)
            _inset(_status(error, tone: HermesStatusTone.warn)),
          for (final slot in _TakeSlot.values) _inset(_takeCard(slot, s)),
          if (_hasBothTakes) ..._auditionControls(s),
        ],
      ),
    );
  }
}

class _ProfileEditorRoute extends MaterialPageRoute<void> {
  _ProfileEditorRoute({required super.builder});

  int coverGeneration = 0;

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    if (nextRoute != null) coverGeneration++;
    super.didChangeNext(nextRoute);
  }
}

class _ProfileEditor extends StatefulWidget {
  const _ProfileEditor({
    required this.studio,
    required this.replyVoice,
    required this.profile,
    this.starter,
    this.history,
    this.comparisonProfile,
    required this.model,
    required this.canImportLegacy,
    required this.pickWav,
  });

  final VoiceProfileStudio studio;
  final LocalVoiceProfile? profile;
  final VoiceStarterSelection? starter;
  final VoiceProfileHistory? history;
  final LocalVoiceProfile? comparisonProfile;
  final VoiceService? replyVoice;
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
  tool,
  compare,
  play,
  stop,
  write,
}

class _ProfileEditorState extends State<_ProfileEditor>
    with WidgetsBindingObserver {
  VoiceProfileStudio get _studio => widget.studio;
  late final _name = TextEditingController(
    text: _isVersion
        ? 'New version'
        : widget.profile?.name ?? widget.starter?.suggestedName,
  );
  late final _transcript = TextEditingController(
    text: widget.profile?.transcript ?? widget.starter?.transcript,
  );
  final _audition = TextEditingController();
  late LocalVoiceProfile? _saved = widget.profile;
  late VoiceProfileTuning _tuning =
      widget.profile?.tuning ??
      widget.starter?.tuning ??
      const VoiceProfileTuning();
  late Uint8List? _reference = widget.starter?.wav.asUnmodifiableView();
  VoiceProfileComparison? _comparison;
  _EditorWork? _work;
  _EditorWork? _lastWork;
  String? _error;
  String? _notice;
  bool _recording = false;
  bool _playRequested = false;
  bool _matchPreviewLevels = false;
  bool _recordedReference = false;
  bool _changedReference = false;
  bool _auditionedDraft = false;
  VoiceProfileStyle? _style;
  bool _foreground = true;
  bool _closed = false;
  int _epoch = 0;
  int _toolForegroundGeneration = 0;

  bool get _current =>
      mounted && !_closed && ModalRoute.isCurrentOf(context) == true;
  bool get _idle => _foreground && _work == null && !_recording;
  bool get _isVersion => widget.history != null;
  bool get _active =>
      _saved != null &&
      _manualProfileId(widget.replyVoice, _studio) == _saved!.id;
  bool get _inUse {
    final id = _saved?.id;
    if (id == null) return false;
    final voice = widget.replyVoice;
    return _studio.activeProfileId == id ||
        (voice != null &&
            PlaybackProfileRoute.values.any(
              (route) => voice.defaultPlaybackProfileId(route) == id,
            ));
  }

  bool get _tuningChanged => _saved?.tuning != _tuning;
  bool get _metadataChanged =>
      _name.text.trim() != _saved?.name ||
      _transcript.text.trim() != _saved?.transcript;
  bool get _hasComparison => _comparison != null || _auditionedDraft;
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
      setState(
        () => _audition.text = _transcript.text.trim().isNotEmpty
            ? _transcript.text.trim()
            : Strings.of(context).localClonePreviewSample,
      );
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
    _auditionedDraft = false;
    _changedReference = true;
    _style = null;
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
    if (state != AppLifecycleState.resumed) _toolForegroundGeneration++;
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
      _auditionedDraft = false;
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

  Future<void> _runTool<T>(
    Future<T> Function() open,
    void Function(T) commit,
    String failure,
  ) {
    late _ProfileEditorRoute route;
    late int coverGeneration;
    late int foregroundGeneration;
    return _run(
      _EditorWork.tool,
      () {
        route = ModalRoute.of(context) as _ProfileEditorRoute;
        coverGeneration = route.coverGeneration;
        foregroundGeneration = _toolForegroundGeneration;
        return open();
      },
      (result) {
        // Count only the tool's own cover. An intervening route can be pushed
        // and popped before this continuation, making isCurrent true again.
        if (_foreground &&
            foregroundGeneration == _toolForegroundGeneration &&
            route.coverGeneration == coverGeneration + 1) {
          commit(result);
        }
      },
      failure,
    );
  }

  Future<void> _editRecording(Strings s) async {
    final reference = _reference;
    if (!_idle || !_current || reference == null) return;
    FocusScope.of(context).unfocus();
    await _runTool(
      () => showVoiceReferenceEditor(
        context,
        wav: reference,
        play: _studio.play,
        stop: _studio.stop,
      ),
      (edited) {
        if (edited == null) return;
        _reference = _snapshot(edited);
        _transcript.clear();
        _changedReference = true;
        _style = null;
        _comparison = null;
        _auditionedDraft = false;
      },
      s.localVoiceProfilesReferenceError,
    );
  }

  Future<void> _openAudition(Strings s) async {
    final reference = _reference;
    if (!_idle || !_current || reference == null || !widget.model) return;
    final draft = VoiceAuditionSample(
      reference: reference,
      transcript: _transcript.text.trim(),
      tuning: _tuning,
    );
    final saved = widget.comparisonProfile;
    var played = false;
    FocusScope.of(context).unfocus();
    await _runTool(
      () => Navigator.of(context).push(
        VoiceStudioAuditionScreen.route(
          studio: _studio,
          saved: () async => saved == null
              ? draft
              : VoiceAuditionSample(
                  reference: await _studio.loadReference(saved.id),
                  transcript: saved.transcript,
                  tuning: saved.tuning,
                ),
          draft: saved == null ? null : draft,
          initialText: _audition.text,
          onDraftPlayed: () => played = true,
        ),
      ),
      (_) {
        if (played) _auditionedDraft = true;
      },
      s.localVoiceProfilesCompareError,
    );
  }

  void _chooseStyle(VoiceProfileStyle style) {
    if (!_idle || !_current || _changedReference) return;
    final base = widget.profile!.tuning;
    final tuning = switch (style) {
      VoiceProfileStyle.conversational => base.copyWith(
        pace: 1,
        pauseScale: 0.92,
      ),
      VoiceProfileStyle.narrator => base.copyWith(
        pace: 0.94,
        pauseScale: 1.14,
        sound: VoiceProfileSound.clear,
      ),
      VoiceProfileStyle.calm => base.copyWith(
        pace: 0.90,
        pauseScale: 1.2,
        sound: VoiceProfileSound.warm,
      ),
      VoiceProfileStyle.custom => base,
    };
    _style = style;
    _name.text = style.label;
    _tuning = tuning;
    _invalidate();
  }

  Future<void> _saveVersion(Strings s) async {
    final reference = _reference;
    final history = widget.history;
    final original = widget.profile;
    if (!_idle ||
        !_named ||
        !_hasComparison ||
        reference == null ||
        history == null ||
        original == null) {
      return;
    }
    final style = _style;
    FocusScope.of(context).unfocus();
    await _run(
      _EditorWork.write,
      () async {
        if (style != null &&
            !_changedReference &&
            _transcript.text.trim() == original.transcript) {
          await history.saveStyle(
            parentId: original.id,
            style: style,
            customTitle: style == VoiceProfileStyle.custom
                ? _name.text.trim()
                : null,
            tuning: _tuning,
          );
        } else {
          await history.saveReferenceVersion(
            parentId: original.id,
            title: _name.text.trim(),
            transcript: _transcript.text.trim(),
            reference: reference,
            tuning: _tuning,
          );
        }
      },
      (_) {
        _comparison = null;
        _auditionedDraft = false;
        _notice = 'Saved to voice history. Playback voice unchanged.';
      },
      s.localVoiceProfilesActionError,
    );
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
      (_tuningChanged ? !_inUse && _hasComparison : _metadataChanged);
  bool get _canApply =>
      _idle && _named && _inUse && _tuningChanged && _hasComparison;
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
      () => _setManualVoice(widget.replyVoice, _studio, id, () => _current),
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
    String? fixedValueHelp,
  }) => TextField(
    key: ValueKey('voice-profile-$id'),
    controller: controller,
    readOnly: !_idle || fixedValueHelp != null,
    maxLines: multiline ? 4 : 1,
    minLines: multiline ? 2 : 1,
    keyboardType: multiline ? TextInputType.multiline : TextInputType.text,
    decoration: InputDecoration(
      labelText: label,
      helperText: fixedValueHelp,
      helperMaxLines: 2,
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
    if (_saved != null && !_isVersion) ...[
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
    if (_reference != null) ...[
      _status(s.localVoiceProfilesReferenceReady, tone: HermesStatusTone.ok),
      if (_saved == null || _isVersion)
        HermesSecondaryButton(
          label: 'Edit recording',
          icon: Icons.graphic_eq_rounded,
          onTap: _idle ? () => _editRecording(s) : null,
        ),
    ],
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
    _EditorWork.tool ||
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

  String _soundLabel(Strings s, VoiceProfileSound sound) => switch (sound) {
    VoiceProfileSound.neutral => s.localVoiceToneNeutral,
    VoiceProfileSound.warm => s.localVoiceToneWarm,
    VoiceProfileSound.clear => s.localVoiceToneClear,
    VoiceProfileSound.softS => s.localVoiceToneSoftS,
  };

  Future<void> _pickTone(Strings s) async {
    final epoch = _epoch;
    var covered = false;
    final picked = await showHermesOptions<VoiceProfileSound>(
      context: context,
      title: s.localVoiceTone,
      subtitle: s.localVoiceToneHelp,
      selected: _tuning.sound,
      onCoveringPageChanged: (value) => covered = value,
      options: [
        for (final sound in VoiceProfileSound.values)
          HermesOption(value: sound, label: _soundLabel(s, sound)),
      ],
    );
    if (!mounted ||
        covered ||
        !_idle ||
        epoch != _epoch ||
        picked == null ||
        picked == _tuning.sound ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    _adjust(_tuning.copyWith(sound: picked));
  }

  List<Widget> _sliders(Strings s) {
    final t = _tuning;
    return [
      HermesSelectRow(
        title: s.localVoiceTone,
        value: _soundLabel(s, t.sound),
        onTap: _idle ? () => _pickTone(s) : null,
      ),
      _slider(
        'pace',
        s.localVoiceProfilesPace,
        t.pace,
        VoiceProfileTuning.minPace,
        VoiceProfileTuning.maxPace,
        35,
        (v) => t.copyWith(pace: v),
      ),
      _slider(
        'pitch',
        s.localVoiceProfilesPitch,
        t.pitchSemitones,
        VoiceProfileTuning.minPitch,
        VoiceProfileTuning.maxPitch,
        16,
        (v) => t.copyWith(pitchSemitones: v),
      ),
      _slider(
        'pause',
        s.localVoiceProfilesPause,
        t.pauseScale,
        VoiceProfileTuning.minPause,
        VoiceProfileTuning.maxPause,
        25,
        (v) => t.copyWith(pauseScale: v),
      ),
      _slider(
        'output',
        s.localVoiceProfilesOutput,
        t.outputDb,
        VoiceProfileTuning.minOutputDb,
        VoiceProfileTuning.maxOutputDb,
        30,
        (v) => t.copyWith(outputDb: v),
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
    final suggestion = VoiceFidelityCoach.suggest(result, _tuning);
    final suggestedValues = [
      if (suggestion.pace case final value?)
        '${s.localVoiceProfilesPace}: ${_number(value, 2)}',
      if (suggestion.pitchSemitones case final value?)
        '${s.localVoiceProfilesPitch}: ${_number(value, 2)}',
      if (suggestion.pauseScale case final value?)
        '${s.localVoiceProfilesPause}: ${_number(value, 2)}',
    ].join(' · ');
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
      if (!suggestion.isEmpty) ...[
        _support(context, s.localVoiceProfilesFidelityDraftHelp),
        _support(context, suggestedValues),
        HermesSecondaryButton(
          label: s.localVoiceProfilesTryFidelity,
          onTap: _idle
              ? () => _adjust(
                  _tuning.copyWith(
                    pace: suggestion.pace,
                    pitchSemitones: suggestion.pitchSemitones,
                    pauseScale: suggestion.pauseScale,
                  ),
                )
              : null,
        ),
      ],
      metric(s.localVoiceProfilesDuration, (m) => m.durationSeconds, 2),
      metric(s.localVoiceProfilesSpeechSpan, (m) => m.speechSeconds, 2),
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
        title: _isVersion
            ? 'New voice version or style'
            : _saved == null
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
              fixedValueHelp:
                  _style != null && _style != VoiceProfileStyle.custom
                  ? 'Choose Custom to use a different name.'
                  : null,
            ),
          ),
          for (final child in _referenceControls(s)) _inset(child),
          _inset(HermesSectionHeader(s.localVoiceProfilesTuning)),
          if (_isVersion && !_changedReference)
            _inset(
              Wrap(
                spacing: 8,
                children: [
                  for (final style in VoiceProfileStyle.values)
                    ChoiceChip(
                      label: Text(style.label),
                      selected: _style == style,
                      onSelected: _idle ? (_) => _chooseStyle(style) : null,
                    ),
                ],
              ),
            ),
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
              label: 'Audition bench',
              icon: Icons.headphones_rounded,
              onTap: _idle && widget.model && _reference != null
                  ? () => _openAudition(s)
                  : null,
            ),
          ),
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
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final child in _results(result, s)) _inset(child),
              ],
            ),
          if (!_hasComparison && widget.model)
            _inset(_support(context, s.localVoiceProfilesCompareFirst)),
          if (_error case final error? when !_referenceFeedback)
            _inset(_status(error, tone: HermesStatusTone.warn)),
          if (_notice case final notice? when !_referenceFeedback)
            _inset(_status(notice)),
          if (_isVersion)
            _inset(
              HermesPrimaryButton(
                label: 'Save as new version',
                onTap: _idle && _named && _hasComparison
                    ? () => _saveVersion(s)
                    : null,
              ),
            )
          else if (_inUse && _tuningChanged) ...[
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
