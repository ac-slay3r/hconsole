import 'dart:math' as math;
import 'dart:typed_data';

import 'local_voice_clone_sample.dart';

typedef VoiceReferencePeak = ({int low, int high, bool clipped});
typedef VoiceReferenceSpan = ({int start, int end});

/// Waveform and approximate quality hints for the unedited recording.
final class VoiceReferenceAnalysis {
  const VoiceReferenceAnalysis._(this.peaks, this.silences, this.clippedFrames);

  final List<VoiceReferencePeak> peaks;
  final List<VoiceReferenceSpan> silences;
  final int clippedFrames;
}

/// A private, in-memory PCM16 reference draft. Offsets are mono frames, with
/// the end exclusive; callers never receive a view of the retained input.
final class VoiceReferenceEdit {
  VoiceReferenceEdit(Uint8List wav)
    : _original = LocalVoiceCloneSample.canonicalWav(wav);

  static const _headerBytes = 44;
  static const _maxEnvelopeBuckets = 160;
  static const _maxScrubSeconds = 3;
  static const _quietBoundary = 128;
  final Uint8List _original;

  late final int sampleRate = ByteData.sublistView(
    _original,
  ).getUint32(24, Endian.little);
  int get frameCount => (_original.length - _headerBytes) ~/ 2;
  int get minimumTrimFrames => sampleRate;
  late final VoiceReferenceAnalysis analysis = _analyze();

  Uint8List original() => Uint8List.fromList(_original);

  /// An exact start frame and no more than three seconds of audio.
  Uint8List scrub({required int start, required int end}) {
    if (start < 0 || end > frameCount || end <= start) {
      throw ArgumentError('Select a position within the recording.');
    }
    return _slice(start, math.min(end, start + sampleRate * _maxScrubSeconds));
  }

  void _checkTrim(int start, int end) {
    if (start < 0 ||
        end > frameCount ||
        end <= start ||
        end - start < minimumTrimFrames) {
      throw ArgumentError('Select at least one second within the recording.');
    }
  }

  /// A conservative signal floor, not speech detection. Sporadic isolated
  /// spikes do not make an otherwise quiet trim usable.
  bool hasSignal({required int start, required int end}) {
    _checkTrim(start, end);
    final pcm = ByteData.sublistView(_original, _headerBytes);
    var aboveFloor = 0;
    for (var frame = start; frame < end; frame++) {
      if (pcm.getInt16(frame * 2, Endian.little).abs() > _quietBoundary * 2 &&
          ++aboveFloor >= sampleRate ~/ 20) {
        return true;
      }
    }
    return false;
  }

  Uint8List render({
    required int start,
    required int end,
    bool adjustLevel = false,
  }) {
    _checkTrim(start, end);
    final wav = _slice(start, end);
    if (!adjustLevel) return wav;
    final pcm = ByteData.sublistView(wav, _headerBytes);
    var peak = 0;
    for (var offset = 0; offset < pcm.lengthInBytes; offset += 2) {
      peak = math.max(peak, pcm.getInt16(offset, Endian.little).abs());
    }
    // Approach approximately -2.5 dBFS, without making a large change or
    // raising the level of very weak recordings. This won't repair clipping.
    if (peak < 2048) return wav;
    final gain = (24576 / peak).clamp(0.75, 1.5);
    if (gain == 1) return wav;
    for (var offset = 0; offset < pcm.lengthInBytes; offset += 2) {
      final sample = pcm.getInt16(offset, Endian.little);
      pcm.setInt16(offset, (sample * gain).round(), Endian.little);
    }
    return wav;
  }

  VoiceReferenceAnalysis _analyze() {
    final pcm = ByteData.sublistView(_original, _headerBytes);
    final buckets = math.min(frameCount, _maxEnvelopeBuckets);
    final quietFrames = sampleRate ~/ 2;
    final peaks = <VoiceReferencePeak>[];
    final silences = <VoiceReferenceSpan>[];
    var clippedFrames = 0;
    int? quietStart;
    var frame = 0;

    void finishQuiet(int end) {
      final start = quietStart;
      if (start != null && end - start >= quietFrames) {
        silences.add((start: start, end: end));
      }
      quietStart = null;
    }

    for (var bucket = 0; bucket < buckets; bucket++) {
      final end = (bucket + 1) * frameCount ~/ buckets;
      var low = 32767;
      var high = -32768;
      var clipped = false;
      for (; frame < end; frame++) {
        final sample = pcm.getInt16(frame * 2, Endian.little);
        low = math.min(low, sample);
        high = math.max(high, sample);
        // Rail hits may indicate clipping; they are not proof of distortion.
        if (sample == -32768 || sample == 32767) {
          clipped = true;
          clippedFrames++;
        }
        if (sample.abs() <= _quietBoundary) {
          quietStart ??= frame;
        } else if (quietStart != null) {
          finishQuiet(frame);
        }
      }
      peaks.add((low: low, high: high, clipped: clipped));
    }
    finishQuiet(frameCount);
    return VoiceReferenceAnalysis._(
      List.unmodifiable(peaks),
      List.unmodifiable(silences),
      clippedFrames,
    );
  }

  Uint8List _slice(int start, int end) {
    final bytes = (end - start) * 2;
    final wav = Uint8List(_headerBytes + bytes);
    wav.setRange(0, _headerBytes, _original);
    wav.setRange(_headerBytes, wav.length, _original, _headerBytes + start * 2);
    ByteData.sublistView(wav)
      ..setUint32(4, wav.length - 8, Endian.little)
      ..setUint32(40, bytes, Endian.little);
    return wav;
  }
}
