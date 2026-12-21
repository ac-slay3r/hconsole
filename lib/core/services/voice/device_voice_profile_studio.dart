import 'dart:async';
import 'dart:typed_data';

import 'local_voice_clone_sample.dart';
import 'local_voice_clone_synth.dart';
import 'local_voice_profile.dart';
import 'local_voice_profile_audio.dart';
import 'local_voice_profile_selection.dart';
import 'local_voice_profile_store.dart';
import 'tts_engine.dart';
import 'voice_pronunciation_store.dart';

/// Optional playback evidence for surfaces that authorize saving a draft.
abstract interface class VoiceProfileAuditionPlayback {
  Future<bool> playToCompletion(Uint8List wav, {double attenuationDb = 0});
}

/// Coordinates one screen's local audio operations. Neither the client nor a
/// Gateway connection is supplied to the studio.
class DeviceVoiceProfileStudio
    implements
        VoiceProfileStudio,
        VoiceProfileHistory,
        VoiceProfileAuditionPlayback {
  DeviceVoiceProfileStudio({
    required this.store,
    this.pronunciationStore,
    required this.selection,
    this.isDefaultProfile,
    required this.checkModel,
    required this.readLegacyReference,
    required this.prepareAudio,
    required this.canOwnAudio,
    required this.synthesize,
    required this.playPreview,
    this.previewPlaybackFactory,
  });

  final LocalVoiceProfileStore store;
  final VoicePronunciationStore? pronunciationStore;
  final LocalVoiceProfileSelection selection;
  final bool Function(String id)? isDefaultProfile;
  final Future<bool> Function() checkModel;
  final Future<Uint8List?> Function() readLegacyReference;
  final Future<void> Function(bool Function() isCurrent) prepareAudio;
  final bool Function() canOwnAudio;
  final Future<Uint8List> Function(
    LocalVoiceCloneSynth synth,
    Uint8List reference,
    String text,
    bool Function() valid,
  )
  synthesize;
  final Future<void> Function(TtsEngine engine) playPreview;
  final TtsAudioPlaybackFactory? previewPlaybackFactory;

  final _recorder = LocalVoiceCloneSample();
  final _synth = LocalVoiceCloneSynth();
  LocalClonePlaybackEngine? _preview;
  Future<void> _previewCleanup = Future<void>.value();
  bool _mutating = false;
  bool _changingPlayback = false;
  bool _captureOwned = false;
  bool _closed = false;
  int _previewEpoch = 0;
  int _captureEpoch = 0;

  bool get changingPlayback => _changingPlayback;
  bool get captureOwned => _captureOwned;
  @override
  String? get activeProfileId => selection.id;

  @override
  Future<bool> modelInstalled() => checkModel();
  @override
  Future<List<LocalVoiceProfile>> listProfiles() =>
      store.listPlaybackProfiles();
  @override
  Future<Uint8List> loadReference(String id) => store.loadReference(id);
  @override
  Future<Uint8List?> loadExistingCloneReference() => readLegacyReference();

  Future<T> _mutation<T>(
    Future<T> Function() operation, {
    bool playback = false,
  }) async {
    if (_closed || _mutating || (playback && _captureOwned)) {
      throw StateError('Voice library is busy.');
    }
    _mutating = true;
    _changingPlayback = playback;
    try {
      // Invalidate before any preparation or preference write. In particular,
      // a preview suspended before creating its player has nothing to dispose.
      if (playback) await stop();
      return await operation();
    } finally {
      _changingPlayback = false;
      _mutating = false;
    }
  }

  @override
  Future<LocalVoiceProfile> createProfile({
    required String name,
    required String transcript,
    required Uint8List reference,
    required VoiceProfileTuning tuning,
  }) => _mutation(
    () => store.createProfile(
      name: name,
      transcript: transcript,
      reference: reference,
      tuning: tuning,
    ),
  );

  @override
  Future<List<LocalVoiceProfile>> listVersions(String parentId) =>
      store.listVersions(parentId);

  @override
  Future<LocalVoiceProfile> saveReferenceVersion({
    required String parentId,
    required String title,
    required String transcript,
    required Uint8List reference,
    required VoiceProfileTuning tuning,
  }) => _mutation(
    () => store.saveReferenceVersion(
      parentId: parentId,
      title: title,
      transcript: transcript,
      reference: reference,
      tuning: tuning,
    ),
  );

  @override
  Future<LocalVoiceProfile> saveStyle({
    required String parentId,
    String? sourceId,
    required VoiceProfileStyle style,
    String? customTitle,
    required VoiceProfileTuning tuning,
  }) => _mutation(
    () => store.saveStyle(
      parentId: parentId,
      sourceId: sourceId,
      style: style,
      customTitle: customTitle,
      tuning: tuning,
    ),
  );

  @override
  Future<void> updateProfile(
    LocalVoiceProfile profile, {
    bool applyToActive = false,
  }) {
    final active = activeProfileId == profile.id;
    return _mutation(() async {
      if (active && !applyToActive) {
        final current = await store.getProfile(profile.id);
        if (current.tuning != profile.tuning) {
          throw StateError('Confirm applying tuning to the active voice.');
        }
      }
      if (active && applyToActive) await prepareAudio(() => !_closed);
      if (_closed) throw StateError('Voice library is closed.');
      await store.updateProfile(profile);
    }, playback: active && applyToActive);
  }

  @override
  Future<void> deleteProfile(String id) => _mutation(() async {
    final rules = pronunciationStore;
    if (rules == null) throw StateError('Could not delete the voice profile.');
    await rules.removeProfile(
      id,
      (clearRules) => store.deleteProfile(
        id,
        beforeDelete: () async {
          if (selection.references(id) ||
              (isDefaultProfile?.call(id) ?? false)) {
            throw StateError('Switch voices before deleting the active one.');
          }
          await clearRules();
        },
      ),
    );
  });

  @override
  Future<void> useProfile(String id) => _mutation(() async {
    if (!await checkModel()) throw StateError('Install the voice model first.');
    await store.withValidatedPlaybackProfile(id, (_) async {
      if (_closed) throw StateError('Voice library is closed.');
      await selection.select(id);
    });
  }, playback: true);

  @override
  Future<void> usePreviousVoice() => _mutation(() async {
    if (_closed) throw StateError('Voice library is closed.');
    await selection.restore();
  }, playback: true);

  /// The Chat picker changes only future selection, not any audio owner. It
  /// shares the library writer with Studio, with a final UI ownership check
  /// immediately before starting the preference write.
  Future<bool> selectReplyPlaybackProfile(
    String? id, {
    required bool Function() isCurrent,
  }) => _mutation(() async {
    if (!isCurrent()) return false;
    if (id != null) {
      if (!await checkModel()) {
        throw StateError('Install the voice model first.');
      }
      return store.withValidatedPlaybackProfile(id, (_) async {
        if (_closed || !isCurrent()) return false;
        await selection.select(id);
        return true;
      });
    }
    if (_closed || !isCurrent()) return false;
    await selection.restore();
    return true;
  });

  @override
  Future<void> startRecording() async {
    if (_captureOwned || _closed || _changingPlayback) {
      throw StateError('Recording is unavailable.');
    }
    final epoch = ++_captureEpoch;
    _captureOwned = true;
    try {
      await stop();
      if (_closed || epoch != _captureEpoch) return;
      await prepareAudio(() => !_closed && epoch == _captureEpoch);
      if (_closed || epoch != _captureEpoch) return;
      if (!canOwnAudio()) throw StateError('Recording is unavailable.');
      await _recorder.startRecording();
    } catch (_) {
      if (epoch == _captureEpoch) _captureOwned = false;
      rethrow;
    }
  }

  @override
  Future<Uint8List?> stopRecording() async {
    if (!_captureOwned) return null;
    final epoch = _captureEpoch;
    try {
      final wav = await _recorder.stopRecording();
      return _closed || epoch != _captureEpoch ? null : wav;
    } finally {
      if (epoch == _captureEpoch) _captureOwned = false;
    }
  }

  @override
  Future<void> cancelRecording() async {
    final epoch = ++_captureEpoch;
    try {
      await _recorder.cancelRecording();
    } finally {
      if (epoch == _captureEpoch) _captureOwned = false;
    }
  }

  bool _previewCurrent(int epoch) =>
      !_closed &&
      !_captureOwned &&
      !_changingPlayback &&
      epoch == _previewEpoch &&
      canOwnAudio();

  @override
  Future<VoiceProfileComparison> compare({
    required Uint8List reference,
    required String referenceTranscript,
    required String text,
    required VoiceProfileTuning tuning,
  }) async {
    final epoch = ++_previewEpoch;
    await _stopPreviewWork();
    if (!_previewCurrent(epoch)) {
      throw const LocalVoiceCloneSynthesisCancelled();
    }
    await prepareAudio(() => _previewCurrent(epoch));
    if (!_previewCurrent(epoch)) {
      throw const LocalVoiceCloneSynthesisCancelled();
    }
    final clone = await synthesize(
      _synth,
      reference,
      text,
      () => _previewCurrent(epoch),
    );
    if (!_previewCurrent(epoch)) {
      throw const LocalVoiceCloneSynthesisCancelled();
    }
    final result = await LocalVoiceProfileAudio.compare(
      reference: reference,
      clone: clone,
      referenceTranscript: referenceTranscript,
      text: text,
      tuning: tuning,
    );
    if (!_previewCurrent(epoch)) {
      throw const LocalVoiceCloneSynthesisCancelled();
    }
    return result;
  }

  @override
  Future<void> play(Uint8List wav, {double attenuationDb = 0}) async {
    await playToCompletion(wav, attenuationDb: attenuationDb);
  }

  @override
  Future<bool> playToCompletion(
    Uint8List wav, {
    double attenuationDb = 0,
  }) async {
    if (!attenuationDb.isFinite ||
        attenuationDb > 0 ||
        attenuationDb < VoiceProfileTuning.minOutputDb) {
      throw ArgumentError('Invalid preview level adjustment.');
    }
    final epoch = ++_previewEpoch;
    await _stopPreviewWork();
    if (!_previewCurrent(epoch)) return false;
    await prepareAudio(() => _previewCurrent(epoch));
    if (!_previewCurrent(epoch)) return false;
    var completed = false;
    final engine = LocalClonePlaybackEngine(
      playbackFactory: previewPlaybackFactory,
      ownsPlayback: () => _previewCurrent(epoch),
      onCompleted: () => completed = true,
      synthesize: (_, _) async => attenuationDb == 0
          ? wav
          : LocalVoiceProfileAudio.tune(
              wav,
              VoiceProfileTuning(outputDb: attenuationDb),
            ),
    );
    _preview = engine;
    try {
      await playPreview(engine);
    } finally {
      if (identical(_preview, engine)) _preview = null;
      await engine.dispose();
    }
    return completed && _previewCurrent(epoch);
  }

  @override
  Future<void> stop() {
    _previewEpoch++;
    return _stopPreviewWork();
  }

  Future<void> _stopPreviewWork() {
    final preview = _preview;
    _preview = null;
    final cleanup = Future.wait<void>([
      _previewCleanup,
      _synth.cancel(),
      if (preview != null) preview.dispose(),
    ]).then<void>((_) {});
    _previewCleanup = cleanup.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return cleanup;
  }

  Future<void> close() async {
    _closed = true;
    await Future.wait<void>([stop(), _recorder.dispose()]);
  }
}
