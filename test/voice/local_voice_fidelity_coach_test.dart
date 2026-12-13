import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_fidelity_coach.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';

VoiceProfileMetrics metrics({
  double duration = 5,
  double? speech = 4,
  double pauses = 0.5,
  double? pitch = 160,
  double level = -22,
  double? wpm = 120,
}) => VoiceProfileMetrics(
  durationSeconds: duration,
  speechSeconds: speech,
  pauseSeconds: pauses,
  levelDbfs: level,
  medianPitchHz: pitch,
  scriptWordsPerMinute: wpm,
);

VoiceProfileComparison clips(
  VoiceProfileMetrics original,
  VoiceProfileMetrics tuned, {
  bool sameWords = true,
}) => VoiceProfileComparison(
  original: VoiceProfilePreview(wav: Uint8List(0), metrics: original),
  clone: VoiceProfilePreview(wav: Uint8List(0), metrics: tuned),
  tuned: VoiceProfilePreview(wav: Uint8List(0), metrics: tuned),
  sameWords: sameWords,
);

void main() {
  test('matched samples suggest small independent corrections', () {
    final result = VoiceFidelityCoach.suggest(
      clips(
        metrics(),
        metrics(speech: 3.5, pauses: 0.4, pitch: 156, level: -23),
      ),
      const VoiceProfileTuning(outputDb: -2),
    );
    expect(result.pace, closeTo(0.92, 0.0001));
    expect(result.pitchSemitones, 0.5);
    expect(result.pauseScale, 1.25);
  });

  test('different words or weak activity suppress correction', () {
    expect(
      VoiceFidelityCoach.suggest(
        clips(metrics(), metrics(speech: 2), sameWords: false),
        const VoiceProfileTuning(),
      ).isEmpty,
      isTrue,
    );
    expect(
      VoiceFidelityCoach.suggest(
        clips(metrics(), metrics(speech: 0.3, pitch: 220)),
        const VoiceProfileTuning(),
      ).isEmpty,
      isTrue,
    );
  });

  test('padding and gain alone do not generate suggestions', () {
    final result = VoiceFidelityCoach.suggest(
      clips(metrics(duration: 6), metrics(duration: 5.5, level: -30)),
      const VoiceProfileTuning(),
    );
    expect(result.isEmpty, isTrue);
  });

  test('missing pitch and nonmeasurable pauses do not imply corrections', () {
    final result = VoiceFidelityCoach.suggest(
      clips(metrics(), metrics(pauses: 0, pitch: null)),
      const VoiceProfileTuning(),
    );
    expect(result.isEmpty, isTrue);
  });

  test('near-limit adjustments stay valid and no-op changes are omitted', () {
    final result = VoiceFidelityCoach.suggest(
      clips(metrics(), metrics(speech: 2, pauses: 0.2, pitch: 90)),
      const VoiceProfileTuning(pace: 0.87, pitchSemitones: 2, pauseScale: 1.7),
    );
    expect(result.pace, 0.85);
    expect(result.pitchSemitones, isNull);
    expect(result.pauseScale, 1.75);
  });

  test('rejects invalid metrics and no voice evidence', () {
    for (final bad in [
      metrics(speech: double.nan),
      metrics(speech: 9),
      metrics(wpm: null),
      metrics(level: -75),
    ]) {
      expect(
        VoiceFidelityCoach.suggest(
          clips(metrics(), bad),
          const VoiceProfileTuning(),
        ).isEmpty,
        isTrue,
      );
    }
  });
}
