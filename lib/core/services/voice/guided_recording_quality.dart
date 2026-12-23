import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'local_voice_clone_sample.dart';

/// Capture advisories only: energy is a proxy, not a speech detector or a score.
final class GuidedRecordingQuality {
  const GuidedRecordingQuality._({
    required this.clipping,
    required this.lowLevel,
    required this.longSilence,
  });

  final bool clipping;
  final bool lowLevel;
  final bool longSilence;

  static bool _inspecting = false;

  /// Validate the reference cap before making a private worker copy. Only
  /// advisory flags come back; the caller keeps its exact original recording.
  static Future<GuidedRecordingQuality> inspect(Uint8List wav) async {
    if (_inspecting) throw StateError('Recording analysis is busy.');
    LocalVoiceCloneSample.validate(wav);
    _inspecting = true;
    try {
      return await _inspectRecording(TransferableTypedData.fromList([wav]));
    } finally {
      _inspecting = false;
    }
  }
}

Future<GuidedRecordingQuality> _inspectRecording(TransferableTypedData input) =>
    Isolate.run(() => _measure(input), debugName: 'guided-recording-quality');

GuidedRecordingQuality _measure(TransferableTypedData input) {
  // The caller has already checked the byte and duration caps, the PCM layout,
  // and all chunk boundaries. Walk the bounded RIFF header without rewriting it.
  final wav = input.materialize().asByteData();
  var rate = 0;
  var offset = 0;
  var count = 0;
  for (var pos = 12; pos < wav.lengthInBytes;) {
    final id = wav.getUint32(pos);
    final size = wav.getUint32(pos + 4, Endian.little);
    if (id == 0x666d7420) rate = wav.getUint32(pos + 12, Endian.little);
    if (id == 0x64617461) {
      offset = pos + 8;
      count = size ~/ 2;
      break;
    }
    pos += 8 + size + (size & 1);
  }

  // 20 ms AC-RMS windows ignore DC. At most 1,500 windows for a reference.
  final hop = rate ~/ 50;
  final energy = Float64List((count + hop - 1) ~/ hop);
  var rails = 0;
  var railRun = 0;
  var consecutiveRails = false;
  for (var frame = 0, start = 0; start < count; frame++, start += hop) {
    final end = math.min(count, start + hop);
    var sum = 0;
    var squares = 0;
    for (var i = start; i < end; i++) {
      final sample = wav.getInt16(offset + i * 2, Endian.little);
      sum += sample;
      squares += sample * sample;
      if (sample.abs() >= 32760) {
        rails++;
        if (++railRun >= 3) consecutiveRails = true;
      } else {
        railRun = 0;
      }
    }
    final n = end - start;
    energy[frame] = math.sqrt(math.max(0, squares / n - (sum / n) * (sum / n)));
  }

  // Estimate the level from non-quiet frames, not from leading/trailing
  // silence. The capped relative floor tolerates a little room noise.
  final nonQuiet = energy.where((rms) => rms >= 26).toList()..sort();
  final typical = nonQuiet.isEmpty
      ? 0.0
      : nonQuiet[((nonQuiet.length - 1) * .75).round()];
  final threshold = (typical * .075).clamp(26.0, 260.0);
  var activeSamples = 0;
  var quietSamples = 0;
  var longestQuiet = 0;
  for (var i = 0; i < energy.length; i++) {
    final frameSamples = math.min(hop, count - i * hop);
    if (energy[i] < threshold) {
      quietSamples += frameSamples;
      longestQuiet = math.max(longestQuiet, quietSamples);
    } else {
      quietSamples = 0;
      activeSamples += frameSamples;
    }
  }
  return GuidedRecordingQuality._(
    clipping: consecutiveRails || rails >= math.max(6, (count / 1000).ceil()),
    lowLevel: typical < 520 || activeSamples < rate * .3,
    longSilence: longestQuiet >= rate * 1.25,
  );
}
