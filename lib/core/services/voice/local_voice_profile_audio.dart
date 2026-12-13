import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'local_voice_profile.dart';

part 'local_voice_profile_audio_dsp.dart';

/// Local PCM analysis and playback adjustments; never changes the source WAV.
/// Supports mono PCM16 at 16, 24, 44.1, or 48 kHz, up to 180 seconds.
abstract final class LocalVoiceProfileAudio {
  /// Validates the bounded WAV and rounds its PCM duration up to a microsecond.
  static Duration wavDuration(Uint8List wav) {
    final pcm = _PcmWav.parse(wav);
    final micros = pcm.samples * Duration.microsecondsPerSecond;
    return Duration(microseconds: (micros + pcm.rate - 1) ~/ pcm.rate);
  }

  /// The studio may hold three WAVs at once, each at most 90 seconds.
  static Future<VoiceProfileComparison> compare({
    required Uint8List reference,
    required Uint8List clone,
    required String referenceTranscript,
    required String text,
    required VoiceProfileTuning tuning,
  }) async {
    _checkTuning(tuning);
    final originalPcm = _PcmWav.parse(reference);
    final clonePcm = _PcmWav.parse(clone);
    if (originalPcm.samples > _maxComparisonSeconds * originalPcm.rate ||
        clonePcm.samples > _maxComparisonSeconds * clonePcm.rate) {
      throw const FormatException('Studio comparison WAVs exceed 90 seconds.');
    }
    if (referenceTranscript.length > 16384 || text.length > 16384) {
      throw ArgumentError('Voice profile comparison scripts are too long.');
    }
    return _withWorker(
      () => _runComparison((
        TransferableTypedData.fromList([reference]),
        originalPcm,
        TransferableTypedData.fromList([clone]),
        clonePcm,
        referenceTranscript,
        text,
        tuning,
      )),
      comparison: true,
    );
  }

  static Future<Uint8List> tune(
    Uint8List wav,
    VoiceProfileTuning tuning,
  ) async {
    _checkTuning(tuning);
    final pcm = _PcmWav.parse(wav);
    if (tuning.isNeutral) return wav;
    return _withWorker(
      () => _runTuning((TransferableTypedData.fromList([wav]), pcm, tuning)),
    );
  }
}

typedef _ComparisonJob = (
  TransferableTypedData,
  _PcmWav,
  TransferableTypedData,
  _PcmWav,
  String,
  String,
  VoiceProfileTuning,
);

typedef _TuningJob = (TransferableTypedData, _PcmWav, VoiceProfileTuning);

// A comparison retains more buffers than a single-WAV tune. One can overlap
// playback, but reject a second comparison before transferring either WAV.
int _activeWorkers = 0;
bool _comparisonActive = false;
Future<T> _withWorker<T>(
  Future<T> Function() run, {
  bool comparison = false,
}) async {
  if (_activeWorkers >= 2 || (comparison && _comparisonActive)) {
    throw StateError('Voice profile audio processing is busy.');
  }
  _activeWorkers++;
  if (comparison) _comparisonActive = true;
  try {
    return await run();
  } finally {
    if (comparison) _comparisonActive = false;
    _activeWorkers--;
  }
}

// The trampolines only capture the bounded snapshots, not the caller or UI.
Future<VoiceProfileComparison> _runComparison(_ComparisonJob job) =>
    Isolate.run(() => _comparePcm(job), debugName: 'voice-profile-comparison');

Future<Uint8List> _runTuning(_TuningJob job) =>
    Isolate.run(() => _tunePcm(job), debugName: 'voice-profile-tuning');

Uint8List _tunePcm(_TuningJob job) {
  final (transfer, pcm, tuning) = job;
  return _renderTuned(
    pcm.read(transfer.materialize().asUint8List()),
    pcm.rate,
    tuning,
  );
}

VoiceProfileComparison _comparePcm(_ComparisonJob job) {
  final (original, originalPcm, clone, clonePcm, transcript, text, tuning) =
      job;
  final expected = _words(transcript);
  final spoken = _words(text);
  var same = expected.isNotEmpty && expected.length == spoken.length;
  for (var i = 0; same && i < expected.length; i++) {
    same = expected[i] == spoken[i];
  }
  final wordCount = same ? expected.length : null;
  VoiceProfilePreview preview(Uint8List wav, Int16List samples, int rate) {
    return VoiceProfilePreview(
      wav: wav,
      metrics: _measure(samples, rate, wordCount),
    );
  }

  final originalWav = original.materialize().asUint8List();
  final cloneWav = clone.materialize().asUint8List();
  final cloneSamples = clonePcm.read(cloneWav);
  final originalPreview = preview(
    originalWav,
    originalPcm.read(originalWav),
    originalPcm.rate,
  );
  final clonePreview = preview(cloneWav, cloneSamples, clonePcm.rate);
  var tunedPreview = clonePreview;
  if (!tuning.isNeutral) {
    final tunedWav = _renderTuned(
      cloneSamples,
      clonePcm.rate,
      tuning,
      maxSeconds: _maxComparisonSeconds,
    );
    final tunedPcm = _PcmWav.parse(tunedWav);
    tunedPreview = preview(tunedWav, tunedPcm.read(tunedWav), tunedPcm.rate);
  }
  return VoiceProfileComparison(
    original: originalPreview,
    clone: clonePreview,
    tuned: tunedPreview,
    sameWords: same,
  );
}

// Both preview and reply use this render. Keep the pre-existing neutral-sound
// gain path exactly as it was, including its rounding and PCM saturation.
Uint8List _renderTuned(
  Int16List source,
  int rate,
  VoiceProfileTuning tuning, {
  int maxSeconds = _maxSeconds,
}) {
  if (tuning.sound == VoiceProfileSound.neutral) {
    return _modulate(source, rate, tuning, maxSeconds: maxSeconds);
  }
  // Tempo, pitch and pauses are edited first. Combine the sound effect and
  // final gain before quantization so boosts need not hard-clip. _modulate
  // returns a new canonical WAV even when there are no timing edits.
  final wav = _modulate(
    source,
    rate,
    tuning.copyWith(outputDb: 0),
    maxSeconds: maxSeconds,
  );
  _shapeSound(ByteData.sublistView(wav, 44), rate, tuning);
  return wav;
}

void _shapeSound(ByteData pcm, int rate, VoiceProfileTuning tuning) {
  const ceiling = 32112.0; // 98% of PCM16 full scale.
  final first = pcm.getInt16(0, Endian.little).toDouble();
  // Two constant-state passes: find the peak, then render with one uniform
  // attenuation only if needed. No additional clip-sized buffer, flat-topped
  // waveform or fast broadband gain change from peak protection.
  var filter = _soundFilter(tuning.sound, rate, first);
  var peak = 0.0;
  for (var i = 0; i < pcm.lengthInBytes; i += 2) {
    peak = math.max(peak, filter(pcm.getInt16(i, Endian.little)).abs());
  }
  var gain = math.pow(10, tuning.outputDb / 20).toDouble();
  if (peak * gain > ceiling) gain = ceiling / peak;
  filter = _soundFilter(tuning.sound, rate, first);
  for (var i = 0; i < pcm.lengthInBytes; i += 2) {
    final sample = filter(pcm.getInt16(i, Endian.little));
    pcm.setInt16(i, _pcm16(sample * gain), Endian.little);
  }
}

double Function(int) _soundFilter(
  VoiceProfileSound sound,
  int rate,
  double first,
) {
  switch (sound) {
    case VoiceProfileSound.neutral:
      return (sample) => sample.toDouble();
    case VoiceProfileSound.warm:
      final body = _SoundLowPass(350, rate, first);
      final treble = _SoundLowPass(2800, rate, first);
      return (sample) =>
          sample +
          0.34 * body.next(sample) -
          0.18 * (sample - treble.next(sample));
    case VoiceProfileSound.clear:
      final body = _SoundLowPass(900, rate, first);
      final presence = _SoundLowPass(4200, rate, first);
      return (sample) {
        final low = body.next(sample);
        return sample + 0.54 * (presence.next(sample) - low) - 0.17 * low;
      };
    case VoiceProfileSound.softS:
      final shelf = _SoundLowPass(3900, rate, first);
      final detector = _SoundLowPass(3900, rate, 0);
      double alpha(double seconds) => 1 - math.exp(-1 / (rate * seconds));
      final envelope = alpha(0.004);
      final attack = alpha(0.002);
      final release = alpha(0.040);
      var highEnergy = 0.0;
      var inputEnergy = 0.0;
      var reduction = 0.0;
      return (sample) {
        final high = sample - shelf.next(sample);
        final s = high - detector.next(high);
        highEnergy += envelope * (s * s - highEnergy);
        inputEnergy += envelope * (sample * sample - inputEnergy);
        // Trigger on the high-band share, not on loud voiced sections. The
        // one-pole treble cut is smoothly un/mixed and never exceeds 58%.
        final share = highEnergy / (inputEnergy + 32 * 32);
        final target = 0.58 * ((share - 0.12) / 0.34).clamp(0.0, 1.0);
        reduction +=
            (target - reduction) * (target > reduction ? attack : release);
        return sample - reduction * high;
      };
  }
}

// Bilinear one-pole low pass. Cutoffs are below Nyquist at every validated
// rate, and the initial state avoids a transient on a nonzero first sample.
final class _SoundLowPass {
  _SoundLowPass(int hz, int rate, this._state) : _g = _coefficient(hz, rate);

  final double _g;
  double _state;

  static double _coefficient(int hz, int rate) {
    final tangent = math.tan(math.pi * hz / rate);
    return tangent / (1 + tangent);
  }

  double next(num sample) {
    final delta = _g * (sample - _state);
    final low = _state + delta;
    _state = low + delta;
    return low;
  }
}

// Punctuation and capitalization are not evidence of different scripts.
// Internal apostrophes stay in the same token (don't is one word).
final _wordPattern = RegExp(
  r"[\p{L}\p{N}][\p{L}\p{N}\p{M}]*(?:'[\p{L}\p{N}][\p{L}\p{N}\p{M}]*)*",
  unicode: true,
);

List<String> _words(String text) => _wordPattern
    .allMatches(text.toLowerCase().replaceAll('\u2019', "'"))
    .map((m) => m[0]!)
    .toList();

void _checkTuning(VoiceProfileTuning tuning) {
  if (!tuning.isValid) {
    throw ArgumentError('Voice profile tuning is outside its supported range.');
  }
}

// Match the local synthesizer's 180-second ceiling, also permitting the rates
// accepted by reference import. Limit ancillary chunks independently of PCM.
const _maxSeconds = 180;
const _maxComparisonSeconds = 90;
const _maxWavBytes = _maxSeconds * 48000 * 2 + 64 * 1024;
const _supportedRates = {16000, 24000, 44100, 48000};

class _PcmWav {
  const _PcmWav(this.rate, this.offset, this.samples);

  final int rate;
  final int offset;
  final int samples;

  Int16List read(Uint8List wav) {
    final start = wav.offsetInBytes + offset;
    if (Endian.host == Endian.little && start.isEven) {
      return Int16List.view(wav.buffer, start, samples);
    }
    final bytes = ByteData.sublistView(wav, offset, offset + samples * 2);
    final pcm = Int16List(samples);
    for (var i = 0; i < samples; i++) {
      pcm[i] = bytes.getInt16(i * 2, Endian.little);
    }
    return pcm;
  }

  // The caller can do this bounded header check before copying into a worker.
  static _PcmWav parse(Uint8List wav) {
    const invalid = FormatException('The audio is not a valid mono PCM16 WAV.');
    if (wav.length < 44 || wav.length > _maxWavBytes) throw invalid;
    final data = ByteData.sublistView(wav);
    int tag(int pos) => data.getUint32(pos);
    int u32(int pos) => data.getUint32(pos, Endian.little);
    int u16(int pos) => data.getUint16(pos, Endian.little);
    if (tag(0) != 0x52494646 ||
        tag(8) != 0x57415645 ||
        u32(4) != wav.length - 8) {
      throw invalid;
    }
    int? rate;
    _PcmWav? pcm;
    var chunks = 0;
    for (var pos = 12; pos < wav.length;) {
      if (wav.length - pos < 8 || ++chunks > 256) throw invalid;
      final id = tag(pos);
      final length = u32(pos + 4);
      final start = pos + 8;
      final end = start + length;
      pos = end + (length & 1);
      if (pos > wav.length || (length.isOdd && wav[end] != 0)) throw invalid;
      if (id == 0x666d7420) {
        // fmt + space
        if (rate != null || (length != 16 && length != 18)) throw invalid;
        rate = u32(start + 4);
        if (u16(start) != 1 ||
            u16(start + 2) != 1 ||
            !_supportedRates.contains(rate) ||
            u32(start + 8) != rate * 2 ||
            u16(start + 12) != 2 ||
            u16(start + 14) != 16 ||
            (length == 18 && u16(start + 16) != 0)) {
          throw invalid;
        }
      } else if (id == 0x64617461) {
        // data
        if (rate == null ||
            pcm != null ||
            length == 0 ||
            length.isOdd ||
            length > _maxSeconds * rate * 2) {
          throw invalid;
        }
        pcm = _PcmWav(rate, start, length ~/ 2);
      }
    }
    if (pcm == null || wav.length - pcm.samples * 2 - 44 > 64 * 1024) {
      throw invalid;
    }
    return pcm;
  }
}
