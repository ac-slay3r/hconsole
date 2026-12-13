import 'dart:math' as math;

import 'local_voice_profile.dart';

/// Optional slider targets for an audition. No score or implicit write.
typedef VoiceFidelitySuggestion = ({
  double? pace,
  double? pitchSemitones,
  double? pauseScale,
});

extension VoiceFidelitySuggestionState on VoiceFidelitySuggestion {
  bool get isEmpty =>
      pace == null && pitchSemitones == null && pauseScale == null;
}

abstract final class VoiceFidelityCoach {
  static const VoiceFidelitySuggestion _none = (
    pace: null,
    pitchSemitones: null,
    pauseScale: null,
  );

  static VoiceFidelitySuggestion suggest(
    VoiceProfileComparison comparison,
    VoiceProfileTuning current,
  ) {
    if (!comparison.sameWords || !current.isValid) return _none;
    final original = comparison.original.metrics;
    final tuned = comparison.tuned.metrics;
    final targetSpeech = _usableSpeech(original);
    final heardSpeech = _usableSpeech(tuned);
    if (targetSpeech == null || heardSpeech == null) return _none;

    final tempoRatio = heardSpeech / targetSpeech;
    final pace = (tempoRatio - 1).abs() < 0.05
        ? null
        : _move(
            current.pace,
            current.pace * tempoRatio,
            0.08,
            VoiceProfileTuning.minPace,
            VoiceProfileTuning.maxPace,
            100,
          );

    final originalHz = _usablePitch(original.medianPitchHz);
    final tunedHz = _usablePitch(tuned.medianPitchHz);
    double? pitchSemitones;
    if (originalHz != null && tunedHz != null) {
      final delta = 12 * math.log(originalHz / tunedHz) / math.ln2;
      if (delta.abs() >= 0.35) {
        pitchSemitones = _move(
          current.pitchSemitones,
          current.pitchSemitones + delta,
          0.75,
          VoiceProfileTuning.minPitch,
          VoiceProfileTuning.maxPitch,
          4,
        );
      }
    }

    double? pauseScale;
    if (original.pauseSeconds >= 0.12 &&
        tuned.pauseSeconds >= 0.12 &&
        (original.pauseSeconds - tuned.pauseSeconds).abs() >= 0.08) {
      pauseScale = _move(
        current.pauseScale,
        current.pauseScale * original.pauseSeconds / tuned.pauseSeconds,
        0.25,
        VoiceProfileTuning.minPause,
        VoiceProfileTuning.maxPause,
        20,
      );
    }
    return (pace: pace, pitchSemitones: pitchSemitones, pauseScale: pauseScale);
  }

  static double? _usableSpeech(VoiceProfileMetrics metrics) {
    final speech = metrics.speechSeconds;
    final wpm = metrics.scriptWordsPerMinute;
    final duration = metrics.durationSeconds;
    final pause = metrics.pauseSeconds;
    if (speech == null ||
        wpm == null ||
        !speech.isFinite ||
        speech < 1 ||
        !wpm.isFinite ||
        wpm <= 0 ||
        !duration.isFinite ||
        !pause.isFinite ||
        pause < 0 ||
        speech + pause > duration + 0.001 ||
        !metrics.levelDbfs.isFinite ||
        metrics.levelDbfs < -55) {
      return null;
    }
    return speech;
  }

  static double? _usablePitch(double? hz) =>
      hz != null && hz.isFinite && hz >= 60 && hz <= 420 ? hz : null;

  static double? _move(
    double current,
    double target,
    double maxStep,
    double min,
    double max,
    int increments,
  ) {
    final low = math.max(min, current - maxStep);
    final high = math.min(max, current + maxStep);
    final stepMin = (low * increments - 1e-9).ceil();
    final stepMax = (high * increments + 1e-9).floor();
    final value =
        (target * increments).round().clamp(stepMin, stepMax) / increments;
    return (value - current).abs() < 1e-9 ? null : value;
  }
}
