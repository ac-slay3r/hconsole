import 'dart:typed_data';

/// Tone shaping for the generated playback copy, not the retained reference.
enum VoiceProfileSound {
  neutral('neutral'),
  warm('warm'),
  clear('clear'),
  softS('softS');

  const VoiceProfileSound(this.storageKey);

  /// Stable HVP1 metadata value, not a display label.
  final String storageKey;
}

/// Persisted per-profile playback adjustments. Neutral leaves the audio intact.
class VoiceProfileTuning {
  const VoiceProfileTuning({
    this.pace = 1,
    this.pitchSemitones = 0,
    this.pauseScale = 1,
    this.outputDb = 0,
    this.sound = VoiceProfileSound.neutral,
  });

  final double pace;
  final double pitchSemitones;
  final double pauseScale;
  final double outputDb;
  final VoiceProfileSound sound;

  static const minPace = 0.85;
  static const maxPace = 1.2;
  static const minPitch = -2.0;
  static const maxPitch = 2.0;
  static const minPause = 0.5;
  static const maxPause = 1.75;
  static const minOutputDb = -9.0;
  static const maxOutputDb = 6.0;

  bool get isNeutral => this == const VoiceProfileTuning();

  VoiceProfileTuning copyWith({
    double? pace,
    double? pitchSemitones,
    double? pauseScale,
    double? outputDb,
    VoiceProfileSound? sound,
  }) => VoiceProfileTuning(
    pace: pace ?? this.pace,
    pitchSemitones: pitchSemitones ?? this.pitchSemitones,
    pauseScale: pauseScale ?? this.pauseScale,
    outputDb: outputDb ?? this.outputDb,
    sound: sound ?? this.sound,
  );

  bool get isValid =>
      _valid(pace, minPace, maxPace) &&
      _valid(pitchSemitones, minPitch, maxPitch) &&
      _valid(pauseScale, minPause, maxPause) &&
      _valid(outputDb, minOutputDb, maxOutputDb);

  static bool _valid(double value, double min, double max) =>
      value.isFinite && value >= min && value <= max;

  @override
  bool operator ==(Object other) =>
      other is VoiceProfileTuning &&
      pace == other.pace &&
      pitchSemitones == other.pitchSemitones &&
      pauseScale == other.pauseScale &&
      outputDb == other.outputDb &&
      sound == other.sound;

  @override
  int get hashCode =>
      Object.hash(pace, pitchSemitones, pauseScale, outputDb, sound);
}

/// Listing metadata only. The separately loaded reference never lives here.
class LocalVoiceProfile {
  const LocalVoiceProfile({
    required this.id,
    required this.name,
    required this.transcript,
    required this.tuning,
    this.version,
  });

  final String id;
  final String name;

  /// What the user says they read in the original, not a transcription result.
  final String transcript;
  final VoiceProfileTuning tuning;

  /// Null for a top-level voice; non-null for an immutable saved snapshot.
  final VoiceProfileVersionInfo? version;
}

/// A label for a saved tuning, not a preset that overwrites the draft.
enum VoiceProfileStyle {
  conversational('conversational', 'Conversational'),
  narrator('narrator', 'Narrator'),
  calm('calm', 'Calm'),
  custom('custom', 'Custom');

  const VoiceProfileStyle(this.storageKey, this.label);
  final String storageKey;
  final String label;
}

class VoiceProfileVersionInfo {
  const VoiceProfileVersionInfo({
    required this.parentId,
    required this.savedAt,
    this.style,
  });

  final String parentId;
  final DateTime savedAt;

  /// Null for a reference version, non-null for a named tuning snapshot.
  final VoiceProfileStyle? style;
}

/// Acoustic measurements, not identity or a voice-match score.
class VoiceProfileMetrics {
  const VoiceProfileMetrics({
    required this.durationSeconds,
    required this.pauseSeconds,
    required this.levelDbfs,
    this.speechSeconds,
    this.medianPitchHz,
    this.lowPitchHz,
    this.highPitchHz,
    this.scriptWordsPerMinute,
  });

  final double durationSeconds;
  final double pauseSeconds;
  final double levelDbfs;

  /// Time inside the detected speech span, excluding measured internal gaps.
  final double? speechSeconds;
  final double? medianPitchHz;
  final double? lowPitchHz;
  final double? highPitchHz;
  final double? scriptWordsPerMinute;
}

/// The actual in-memory WAV used for each measurement and playback.
class VoiceProfilePreview {
  const VoiceProfilePreview({required this.wav, required this.metrics});

  final Uint8List wav;
  final VoiceProfileMetrics metrics;
}

class VoiceProfileComparison {
  const VoiceProfileComparison({
    required this.original,
    required this.clone,
    required this.tuned,
    required this.sameWords,
  });

  final VoiceProfilePreview original;
  final VoiceProfilePreview clone;
  final VoiceProfilePreview tuned;
  final bool sameWords;
}

/// Optional history seam: saves never acquire audio or change a playback choice.
abstract interface class VoiceProfileHistory {
  Future<List<LocalVoiceProfile>> listVersions(String parentId);
  Future<LocalVoiceProfile> saveReferenceVersion({
    required String parentId,
    required String title,
    required String transcript,
    required Uint8List reference,
    required VoiceProfileTuning tuning,
  });
  Future<LocalVoiceProfile> saveStyle({
    required String parentId,
    String? sourceId,
    required VoiceProfileStyle style,
    String? customTitle,
    required VoiceProfileTuning tuning,
  });
}

/// UI seam. Implementations keep reference bytes, preview text and audio local.
abstract interface class VoiceProfileStudio {
  Future<bool> modelInstalled();

  /// Flat playback picker list. Management should show only entries whose
  /// `version` is null, and group snapshots under their original voice.
  Future<List<LocalVoiceProfile>> listProfiles();
  String? get activeProfileId;
  Future<Uint8List> loadReference(String id);
  Future<Uint8List?> loadExistingCloneReference();

  Future<LocalVoiceProfile> createProfile({
    required String name,
    required String transcript,
    required Uint8List reference,
    required VoiceProfileTuning tuning,
  });
  Future<void> updateProfile(
    LocalVoiceProfile profile, {
    bool applyToActive = false,
  });
  Future<void> deleteProfile(String id);
  Future<void> useProfile(String id);
  Future<void> usePreviousVoice();

  Future<void> startRecording();
  Future<Uint8List?> stopRecording();
  Future<void> cancelRecording();

  Future<VoiceProfileComparison> compare({
    required Uint8List reference,
    required String referenceTranscript,
    required String text,
    required VoiceProfileTuning tuning,
  });
  Future<void> play(Uint8List wav, {double attenuationDb = 0});
  Future<void> stop();
}
